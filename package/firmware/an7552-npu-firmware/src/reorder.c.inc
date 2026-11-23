/* SPDX-License-Identifier: MIT */
/* Block-ack receive reordering on core 0, before replay validation.
 *
 * The MT7992 RRO marks frames (repeat, behind its window, flushed) but hands
 * them to the RX completion ring in air order. A client sending one TID to
 * several destination addresses transmits interleaved sequence ranges, and
 * validating those in arrival order rejects the late ones as replays (and
 * the host drops frames marked repeat or old).
 *
 * Core 0 consumes completion descriptors as before, but keeps descriptors of
 * frames that arrive ahead of a gap in a pool (the RX buffer stays in receive
 * state 1, owned by the firmware) and passes them to the normal front path in
 * sequence order once the gap fills, the window moves or a timeout expires.
 * Held frames are not validated yet: they behave like frames still queued in
 * the radio ring, so station and key changes need no special handling.
 * Replay validation stays strict and still decides about every frame.
 * A-MSDU subframes of one MPDU stay contiguous, even when the radio
 * interleaves the subframes of two MPDUs.
 * At an RRO stop the pool is dropped together with the record queue; Linux
 * re-initialises every buffer in receive state 1 before the next start.
 */
#define RO_SESSIONS 8U
#ifndef RO_WINDOW
#define RO_WINDOW 512U		/* sequence numbers per session */
#endif
#ifndef RO_POOL
#define RO_POOL 512U		/* held descriptors, all sessions */
#endif
/* NPU core cycles (mcycle, ~686 MHz on the AN7563). */
#ifndef RO_TIMEOUT
#define RO_TIMEOUT 13720000U	/* gap timeout, about 20 ms */
#endif
/* Subframes of an open A-MSDU follow within microseconds. */
#define RO_BLOCK_TIMEOUT 686000U	/* about 1 ms */
#define RO_IDLE 68600000U	/* sequence restart after about 100 ms idle */
#define RO_SN_MASK 4095U
/* DRAM through the cached alias, like the stack: pool entries, then
 * per-session slot lists. Only core 0 reads or writes this area (no DMA, no
 * Linux), and it reads only entries and slots it wrote before (the occupied
 * map in SRAM guards every read), so the cache cannot return stale data.
 * Uncached, a held frame cost ~10 DDR accesses of ~80 cycles.
 */
#define RO_POOL_NPU AN7552_REORDER_HOST
#define RO_SLOT_NPU (AN7552_REORDER_HOST + RO_POOL * 16)

struct ro_desc {
	uint32_t d0, d1, d2, d3;
	uint32_t split;		/* not a whole single-buffer MPDU: never held */
	uint32_t cont;		/* continues the previous MPDU: not validated */
	uint32_t accept;	/* in sequence despite an RRO repeat/old mark */
};

struct ro_session {
	uint16_t key;		/* wcid << 4 | tid */
	uint16_t head;		/* next sequence number to pass on */
	uint16_t flush_end;	/* flushing: pass on everything before this SN */
	uint16_t held;		/* occupied sequence numbers */
	uint8_t in_use, ready, flushing, blocked;
	uint32_t since;		/* cycle count when the oldest gap was seen */
	uint32_t block_since;	/* cycle count when an A-MSDU was left open */
	uint32_t used;
	uint32_t cookie;	/* replay entry word 1 when the session started */
	uint32_t seen;		/* cycle count of the last frame */
	uint32_t epoch;		/* key-change epoch when cookie was read */
	uint32_t map[RO_WINDOW / 32]; /* occupied slots */
};

struct ro_state {
	uint32_t free_count, deferred, stamp;
	/* Hot path: any session may have frames to pass on; last session hit;
	 * the key-change epoch of this batch (US_EPOCH); last ro_tick() scan.
	 */
	uint32_t any_ready, last, epoch, tick_at;
	struct ro_desc pending;
	uint16_t free_stack[RO_POOL];
	struct ro_session s[RO_SESSIONS];
};

/* The state follows the slot lists, through the cached alias too: core 0
 * touches it for every frame, and an L1 hit costs a few cycles where local
 * SRAM costs ~14.
 */
#define RO_STATE_NPU (RO_SLOT_NPU + RO_SESSIONS * RO_WINDOW * 2)
_Static_assert(RO_POOL * 16 + RO_SESSIONS * RO_WINDOW * 2 +
		       sizeof(struct ro_state) <= AN7552_REORDER_SIZE,
	       "reorder pool and state fit their reservation");
_Static_assert(RO_POOL < 65535 && RO_WINDOW <= 2048 && !(RO_WINDOW % 32),
	       "reorder limits");

/* Statistics, NPU control words 0x7a0..0x7df (unused by Linux). */
#define RO_STAT ((volatile uint32_t *)(uintptr_t)(AN7552_NPU_BASE + 0x7a0))
enum {
	RO_ST_HELD, RO_ST_IN_ORDER, RO_ST_TIMEOUT, RO_ST_OLD, RO_ST_JUMP,
	RO_ST_POOL_FULL, RO_ST_NO_SESSION, RO_ST_DUP, RO_ST_REPEAT,
	RO_ST_OLDPKT, RO_ST_PEAK, RO_ST_BLOCK_TIMEOUT, RO_ST_RESYNC,
	RO_ST_FILLED, RO_ST_REORDERABLE, RO_ST_RESET
};


static inline struct ro_state *ro(void)
{
	return (struct ro_state *)(uintptr_t)RO_STATE_NPU;
}

static inline uint32_t ro_now(void)
{
#if defined(__riscv)
	uint32_t now;

	__asm__ volatile("csrr %0, mcycle" : "=r"(now));
	return now;
#else
	/* Host tests: a clock that advances on every reading. */
	static uint32_t now;

	return now += 1000;
#endif
}

/* Entry words: d1, d2, d3, next entry + 1 | A-MSDU position << 16 |
 * accept << 24.
 */
static inline volatile uint32_t *ro_entry(uint32_t entry)
{
	return (volatile uint32_t *)(uintptr_t)(RO_POOL_NPU + entry * 16);
}

static inline volatile uint16_t *ro_slot(struct ro_session *s, uint32_t sn)
{
	uint32_t index = s - ro()->s;

	return (volatile uint16_t *)(uintptr_t)RO_SLOT_NPU +
	       index * RO_WINDOW + sn % RO_WINDOW;
}

static inline uint32_t ro_occupied(struct ro_session *s, uint32_t sn)
{
	uint32_t pos = sn % RO_WINDOW;

	return (s->map[pos / 32] >> (pos % 32)) & 1;
}

__attribute__((noinline, cold)) static void ro_reset(void)
{
	struct ro_state *r = ro();

	for (uint32_t i = 0; i < RO_POOL; i++)
		r->free_stack[i] = i;
	r->free_count = RO_POOL;
	r->deferred = 0;
	r->stamp = 0;
	r->any_ready = 0;
	r->last = 0;
	r->tick_at = 0;
	for (uint32_t i = 0; i < RO_SESSIONS; i++) {
		struct ro_session *s = &r->s[i];

		s->in_use = s->ready = s->flushing = s->blocked = 0;
		s->held = 0;
		for (uint32_t j = 0; j < RO_WINDOW / 32; j++)
			s->map[j] = 0;
	}
	RO_STAT[RO_ST_RESET]++;
}

static inline uint32_t ro_marked(const struct ro_desc *d)
{
	uint32_t reason = (d->d2 >> 12) & 15;

	return reason == 1 || reason == 2;
}

/* The host drops frames the RRO marked repeat (1) or old (2). A marked
 * frame that is in sequence here is validated like any other; its mark is
 * cleared only if the replay check then accepts it.
 */
static inline void ro_accept(struct ro_desc *d)
{
	d->accept = ro_marked(d);
}

/* Reorder key of a single-buffer, translated, unicast QoS data MPDU. */
static int ro_classify(struct pkt_view *view, const struct ro_desc *d,
		       uint32_t *key, uint32_t *sn, uint32_t *agg)
{
	uint32_t w0, w1, w2, fc, seq, tid, reason = (d->d2 >> 12) & 15;

	if (d->split || view->length < 64)
		return 0;
	w0 = pv_get32(view, 0);
	w1 = pv_get32(view, 4);
	w2 = pv_get32(view, 8);
	if ((w0 >> 27) != 2 || (w0 & 65535) != view->length ||
	    !(w1 & (1U << 16)) || !(w1 & (1U << 19)) ||
	    (w1 & (7U << 23)) || ((w1 >> 27) & 3) >= 2 ||
	    (w1 & 4095) >= AN7552_STATION_COUNT || !(w2 & (1U << 7)) ||
	    (w2 & (1U << 27)))
		return 0;
	fc = pv_get32(view, 32) & 65535;
	seq = pv_get32(view, 40);
	tid = (seq >> 16) & 15;
	if ((fc & 0x8c) != 0x88 || (fc & 0x0400) || (seq & 15) || tid >= 8)
		return 0;
	*key = (w1 & 4095) << 4 | tid;
	*sn = (seq & 65535) >> 4;
	*agg = pv_get32(view, 16) & 3;
#ifdef RO_HOT_STATS
	RO_STAT[RO_ST_REORDERABLE]++;
#endif
	if (reason == 1)
		RO_STAT[RO_ST_REPEAT]++;
	else if (reason == 2)
		RO_STAT[RO_ST_OLDPKT]++;
	return 1;
}

/* The replay entry word 1 changes on every key install of the station; it
 * is re-read (uncached DDR) only when the key-change epoch moved.
 */
static inline void ro_found(struct ro_session *s, uint32_t key, uint32_t sn,
		     uint32_t now)
{
	struct ro_state *r = ro();

	s->used = ++r->stamp;
	/* A new key or a long pause can restart the sequence. */
	if (!s->held && !s->ready && !s->blocked) {
		uint32_t cookie = s->cookie;

		if (s->epoch != r->epoch) {
			cookie = pn_entry(key >> 4)[1];
			s->epoch = r->epoch;
		}
		if (s->cookie != cookie || now - s->seen > RO_IDLE) {
			RO_STAT[RO_ST_RESYNC]++;
			s->head = sn;
			s->cookie = cookie;
		}
	}
	s->seen = now;
}

__attribute__((noinline, cold)) static struct ro_session *
ro_session_find(uint32_t key, uint32_t sn, uint32_t now)
{
	struct ro_state *r = ro();
	struct ro_session *s, *victim = 0;

	for (uint32_t i = 0; i < RO_SESSIONS; i++) {
		s = &r->s[i];
		if (s->in_use && s->key == key) {
			r->last = i;
			ro_found(s, key, sn, now);
			return s;
		}
	}
	for (uint32_t i = 0; i < RO_SESSIONS; i++) {
		s = &r->s[i];
		if (!s->in_use) {
			victim = s;
			break;
		}
		if (s->held || s->ready || s->blocked)
			continue;
		if (!victim || (int32_t)(s->used - victim->used) < 0)
			victim = s;
	}
	if (!victim)
		return 0;
	victim->in_use = 1;
	victim->key = key;
	victim->head = sn;
	victim->held = 0;
	victim->ready = victim->flushing = victim->blocked = 0;
	victim->used = ++r->stamp;
	victim->cookie = pn_entry(key >> 4)[1];
	victim->epoch = r->epoch;
	victim->seen = now;
	r->last = victim - r->s;
	return victim;
}

static inline struct ro_session *ro_session(uint32_t key, uint32_t sn)
{
	struct ro_state *r = ro();
	struct ro_session *s = &r->s[r->last];
	uint32_t now = ro_now();

	if (s->in_use && s->key == key) {
		ro_found(s, key, sn, now);
		return s;
	}
	return ro_session_find(key, sn, now);
}

/* Pass on everything held before end, skipping gaps. */
__attribute__((noinline, cold)) static void ro_flush(struct ro_session *s, uint32_t end)
{
	s->flush_end = end & RO_SN_MASK;
	s->flushing = 1;
	s->ready = 1;
	ro()->any_ready = 1;
	s->blocked = 0;
}

static uint32_t ro_first_held(struct ro_session *s)
{
	for (uint32_t n = 0; n < RO_WINDOW;) {
		uint32_t pos = (s->head + n) % RO_WINDOW;
		uint32_t bits = s->map[pos / 32] >> (pos % 32);

		if (bits) {
			while (!(bits & 1)) {
				bits >>= 1;
				n++;
			}
			return (s->head + n) & RO_SN_MASK;
		}
		n += 32 - pos % 32;
	}
	return s->head;
}

static void ro_unblock(struct ro_session *s)
{
	s->blocked = 0;
	if (s->held && ro_occupied(s, s->head)) {
		s->ready = 1;
		ro()->any_ready = 1;
	}
}

/* The timeouts are 1 ms and more: scan at most every ~100 us. */
#define RO_TICK 68600U

__attribute__((noinline, cold)) static void ro_tick_scan(uint32_t now)
{
	struct ro_state *r = ro();

	r->tick_at = now;

	for (uint32_t i = 0; i < RO_SESSIONS; i++) {
		struct ro_session *s = &r->s[i];

		if (!s->in_use)
			continue;
		if (s->blocked && now - s->block_since > RO_BLOCK_TIMEOUT) {
			ro_unblock(s);
			RO_STAT[RO_ST_BLOCK_TIMEOUT]++;
		}
		if (s->held && !s->ready && now - s->since > RO_TIMEOUT) {
			ro_flush(s, ro_first_held(s));
			RO_STAT[RO_ST_TIMEOUT]++;
		}
	}
}

static inline void ro_tick(void)
{
	uint32_t now = ro_now();

	if (now - ro()->tick_at >= RO_TICK)
		ro_tick_scan(now);
}

/* Next held descriptor that may go on now, if any. */
/* a is before b in the 12-bit sequence space (within half of it). */
static inline int ro_before(uint32_t a, uint32_t b)
{
	uint32_t d = (b - a) & RO_SN_MASK;

	return d && d < 2048;
}

/* Rare: only when some session has frames to pass on. */
__attribute__((noinline, cold)) static int ro_release_slow(struct ro_desc *out)
{
	struct ro_state *r = ro();
	uint32_t still = 0;

	for (uint32_t i = 0; i < RO_SESSIONS; i++) {
		struct ro_session *s = &r->s[i];

		if (!s->ready)
			continue;
		if (s->blocked) {
			still = 1;
			continue;
		}
		for (uint32_t step = 0; step <= RO_WINDOW; step++) {
			if (ro_occupied(s, s->head)) {
				volatile uint16_t *slot = ro_slot(s, s->head);
				uint32_t entry = *slot - 1, meta, agg;
				volatile uint32_t *e = ro_entry(entry);

				out->d1 = e[0];
				out->d2 = e[1];
				out->d3 = e[2];
				meta = e[3];
				out->d0 = AN7552_RX_BUFFER_HOST +
					  ((out->d2 >> 16) - AN7552_RX_TOKEN_BASE) * 2048;
				out->split = 0;
				out->cont = 0;
				out->accept = (meta >> 24) & 1;
				agg = (meta >> 16) & 255;
				*slot = meta & 65535;
				r->free_stack[r->free_count++] = entry;
				if (!(meta & 65535)) {
					uint32_t pos = s->head % RO_WINDOW;

					s->map[pos / 32] &= ~(1U << (pos % 32));
					s->held--;
					s->head = (s->head + 1) & RO_SN_MASK;
					/* The rest of this A-MSDU is still in the ring. */
					if (agg == 3 || agg == 2) {
						s->blocked = 1;
						s->block_since = ro_now();
					}
				}
				return 1;
			}
			/* Skip gaps only while the head is still before the flush
			 * end: the contiguous run after it may already have moved
			 * the head past it, and the head never moves back.
			 */
			if (s->flushing && ro_before(s->head, s->flush_end)) {
				if (!s->held)
					s->head = s->flush_end;
				else
					s->head = (s->head + 1) & RO_SN_MASK;
				continue;
			}
			break;
		}
		s->flushing = 0;
		s->ready = 0;
		if (s->held)
			s->since = ro_now();
	}
	r->any_ready = still;
	return 0;
}

static inline int ro_release(struct ro_desc *out)
{
	return ro()->any_ready ? ro_release_slow(out) : 0;
}

#define RO_EMIT 0
#define RO_HOLD 1
#define RO_DEFER 2

static void ro_advance(struct ro_session *s, uint32_t sn, uint32_t agg)
{
	s->head = (sn + 1) & RO_SN_MASK;
	s->blocked = agg == 3 || agg == 2;
	if (s->blocked)
		s->block_since = ro_now();
	if (s->held && ro_occupied(s, s->head)) {
		s->ready = 1;
		ro()->any_ready = 1;
	}
}

static int ro_hold(struct ro_session *s, struct ro_desc *d,
		   uint32_t sn, uint32_t agg)
{
	struct ro_state *r = ro();
	volatile uint16_t *slot = ro_slot(s, sn);
	uint32_t pos = sn % RO_WINDOW, occupied = ro_occupied(s, sn), entry;

	if (!r->free_count) {
		/* Free the oldest gap of every session that holds frames. */
		RO_STAT[RO_ST_POOL_FULL]++;
		for (uint32_t i = 0; i < RO_SESSIONS; i++)
			if (r->s[i].held)
				ro_flush(&r->s[i], ro_first_held(&r->s[i]) + 1);
		r->pending = *d;
		r->deferred = 1;
		return RO_DEFER;
	}
	ro_accept(d);
	entry = r->free_stack[--r->free_count];
	{
		volatile uint32_t *e = ro_entry(entry);

		e[0] = d->d1;
		e[1] = d->d2;
		e[2] = d->d3;
		e[3] = d->accept << 24 | agg << 16;
	}
	if (!occupied) {
		*slot = entry + 1;
		s->map[pos / 32] |= 1U << (pos % 32);
		if (!s->held++)
			s->since = ro_now();
	} else {
		uint32_t tail = *slot - 1, next;

		while ((next = ro_entry(tail)[3] & 65535))
			tail = next - 1;
		ro_entry(tail)[3] = (ro_entry(tail)[3] & ~65535U) | (entry + 1);
	}
	/* A second MPDU with this sequence number (a retry, or a stale buffer
	 * the RRO marked old) is kept behind the first one: replay validation
	 * accepts at most one of them, whatever their order.
	 */
	if (occupied && agg != 2 && agg != 1)
		RO_STAT[RO_ST_DUP]++;
	RO_STAT[RO_ST_HELD]++;
	if (RO_POOL - r->free_count > RO_STAT[RO_ST_PEAK])
		RO_STAT[RO_ST_PEAK] = RO_POOL - r->free_count;
	return RO_HOLD;
}

/* Decide what to do with a descriptor just taken from the ring. */
static int ro_admit(struct pkt_view *view, struct ro_desc *d)
{
	struct ro_state *r = ro();
	struct ro_session *s;
	uint32_t key, sn, agg, delta;

	if (!ro_classify(view, d, &key, &sn, &agg))
		return RO_EMIT;
	s = ro_session(key, sn);
	if (!s) {
		RO_STAT[RO_ST_NO_SESSION]++;
		return RO_EMIT;
	}
	delta = (sn - s->head) & RO_SN_MASK;
	/* The radio can interleave the subframes of two A-MSDUs. Only the
	 * open MPDU's own last subframe (or a timeout) closes it; until then
	 * nothing newer of this session may pass.
	 */
	if (s->blocked && delta == RO_SN_MASK) {
		if (agg == 2 || agg == 1) {
			if (agg == 1)
				ro_unblock(s);
			ro_accept(d);
			return RO_EMIT;
		}
		/* A new MPDU reusing the open sequence number ends it. */
		ro_unblock(s);
	}
	if (delta >= 2048) {
		/* Already passed on: late frame, replay validation decides. */
		RO_STAT[RO_ST_OLD]++;
		return RO_EMIT;
	}
	if (!delta) {
		if (s->blocked)
			return ro_hold(s, d, sn, agg);
		if (s->held)
			RO_STAT[RO_ST_FILLED]++;
#ifdef RO_HOT_STATS
		else
			RO_STAT[RO_ST_IN_ORDER]++;
#endif
		ro_accept(d);
		ro_advance(s, sn, agg);
		return RO_EMIT;
	}
	if (delta >= RO_WINDOW && ro_marked(d)) {
		/* The RRO also releases long-stale buffers marked old: they must
		 * never move the window. The host drops them as before.
		 */
		RO_STAT[RO_ST_OLD]++;
		return RO_EMIT;
	}
	if (delta >= RO_WINDOW) {
		/* Far ahead: pass on everything held, restart the window here. */
		RO_STAT[RO_ST_JUMP]++;
		if (!s->held) {
			ro_accept(d);
			ro_advance(s, sn, agg);
			return RO_EMIT;
		}
		ro_flush(s, sn);
		r->pending = *d;
		r->deferred = 1;
		return RO_DEFER;
	}
	return ro_hold(s, d, sn, agg);
}
