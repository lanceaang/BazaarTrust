;; BazaarTrust - On-chain marketplace seller reputation system
;; Evaluates fulfillment speed, dispute rate, and counterparty feedback

;; ============================================================
;; Constants
;; ============================================================

(define-constant CONTRACT-OWNER tx-sender)

;; Error codes
(define-constant ERR-NOT-AUTHORIZED       (err u100))
(define-constant ERR-SELLER-NOT-FOUND     (err u101))
(define-constant ERR-ORDER-NOT-FOUND      (err u102))
(define-constant ERR-ORDER-ALREADY-EXISTS (err u103))
(define-constant ERR-INVALID-STATUS       (err u104))
(define-constant ERR-ALREADY-REVIEWED     (err u105))
(define-constant ERR-SELF-REVIEW          (err u106))
(define-constant ERR-INVALID-RATING       (err u107))
(define-constant ERR-ORDER-NOT-COMPLETE   (err u108))
(define-constant ERR-DISPUTE-EXISTS       (err u109))
(define-constant ERR-NO-DISPUTE           (err u110))
(define-constant ERR-SELLER-SUSPENDED     (err u111))
(define-constant ERR-INVALID-PARAM        (err u112))
(define-constant ERR-NOT-REGISTERED       (err u113))
(define-constant ERR-ALREADY-REGISTERED   (err u114))

;; Order status codes
(define-constant STATUS-PENDING    u1)
(define-constant STATUS-SHIPPED    u2)
(define-constant STATUS-COMPLETED  u3)
(define-constant STATUS-DISPUTED   u4)
(define-constant STATUS-RESOLVED   u5)
(define-constant STATUS-CANCELLED  u6)

;; Score weights (out of 100 total)
;; fulfillment-speed: 30, dispute-rate: 40, feedback: 30
(define-constant WEIGHT-SPEED    u30)
(define-constant WEIGHT-DISPUTE  u40)
(define-constant WEIGHT-FEEDBACK u30)

;; Fulfillment speed thresholds (in Stacks blocks, ~10 min per block)
;; ~1 day  = 144 blocks
;; ~3 days = 432 blocks
;; ~7 days = 1008 blocks
(define-constant SPEED-EXCELLENT u144)
(define-constant SPEED-GOOD      u432)
(define-constant SPEED-FAIR      u1008)

;; Suspension threshold: trust score below this triggers auto-suspension
(define-constant SUSPENSION-THRESHOLD u20)

;; Minimum completed orders before trust score is considered meaningful
(define-constant MIN-ORDERS-FOR-SCORE u3)

;; ============================================================
;; Data Maps and Variables
;; ============================================================

;; Global order counter
(define-data-var next-order-id uint u1)

;; Seller profile
(define-map sellers
  { seller: principal }
  {
    registered-at:      uint,   ;; block height of registration
    total-orders:       uint,
    completed-orders:   uint,
    cancelled-orders:   uint,
    dispute-count:      uint,   ;; orders that entered dispute
    dispute-lost-count: uint,   ;; disputes resolved against seller
    total-feedback:     uint,   ;; sum of all feedback ratings received
    feedback-count:     uint,   ;; number of feedback entries
    total-speed-score:  uint,   ;; cumulative speed score (0-100 per order)
    speed-count:        uint,   ;; orders with speed score recorded
    trust-score:        uint,   ;; computed 0-100 trust score
    suspended:          bool,
    last-updated:       uint    ;; block height of last update
  }
)

;; Order record
(define-map orders
  { order-id: uint }
  {
    buyer:              principal,
    seller:             principal,
    created-at:         uint,   ;; block height when order placed
    shipped-at:         uint,   ;; block height when marked shipped (0 = not yet)
    completed-at:       uint,   ;; block height when completed (0 = not yet)
    status:             uint,
    dispute-reason:     (string-ascii 256),
    dispute-raised-by:  (optional principal),
    dispute-resolution: (string-ascii 256),
    reviewer:           (optional principal)  ;; buyer who left feedback
  }
)

;; Feedback record per order
(define-map feedback
  { order-id: uint }
  {
    rating:       uint,   ;; 1-5
    comment:      (string-ascii 512),
    submitted-at: uint
  }
)

;; Dispute record
(define-map disputes
  { order-id: uint }
  {
    raised-by:   principal,
    raised-at:   uint,
    reason:      (string-ascii 256),
    resolved:    bool,
    resolved-at: uint,
    outcome:     (string-ascii 64)  ;; "seller-win", "buyer-win", "split"
  }
)

;; Moderator whitelist
(define-map moderators
  { moderator: principal }
  { active: bool }
)

;; ============================================================
;; Private Helpers
;; ============================================================

(define-private (is-moderator (addr principal))
  (default-to false (get active (map-get? moderators { moderator: addr })))
)

(define-private (is-owner)
  (is-eq tx-sender CONTRACT-OWNER)
)

;; Compute the speed score (0-100) based on blocks elapsed between
;; order creation and shipment confirmation.
(define-private (compute-speed-score (created-at uint) (shipped-at uint))
  (let ((elapsed (- shipped-at created-at)))
    (if (<= elapsed SPEED-EXCELLENT)
      u100
      (if (<= elapsed SPEED-GOOD)
        u75
        (if (<= elapsed SPEED-FAIR)
          u50
          u20)
      )
    )
  )
)

;; Compute trust score from raw seller stats. Returns 0-100.
(define-private (compute-trust-score
    (completed-orders   uint)
    (dispute-count      uint)
    (dispute-lost-count uint)
    (total-speed-score  uint)
    (speed-count        uint)
    (total-feedback     uint)
    (feedback-count     uint))
  (let (
    ;; --- Feedback component (0-100) ---
    ;; ratings are 1-5; map average to 0-100 via (avg - 1) * 25
    (avg-feedback
      (if (> feedback-count u0)
        (let ((avg-raw (/ total-feedback feedback-count)))
          (* (- avg-raw u1) u25))
        u50  ;; neutral default when no feedback yet
      )
    )
    ;; --- Speed component (0-100) ---
    (avg-speed
      (if (> speed-count u0)
        (/ total-speed-score speed-count)
        u50  ;; neutral default
      )
    )
    ;; --- Dispute component (0-100) ---
    ;; Penalise both dispute rate and proportion of lost disputes.
    (dispute-score
      (if (is-eq completed-orders u0)
        u100
        (let (
          (dispute-rate
            (if (> dispute-count u0)
              (/ (* dispute-count u100) completed-orders)
              u0)
          )
          (lost-rate
            (if (> dispute-lost-count u0)
              (/ (* dispute-lost-count u100) completed-orders)
              u0)
          )
          (rate-penalty (if (> dispute-rate u80) u80 dispute-rate))
          (lost-penalty (if (> lost-rate u60) u60 lost-rate))
          (total-penalty (+ rate-penalty lost-penalty))
        )
        (if (>= total-penalty u100) u0 (- u100 total-penalty))
        )
      )
    )
  )
  (let (
    (weighted (+ (* avg-speed WEIGHT-SPEED)
                 (* dispute-score WEIGHT-DISPUTE)
                 (* avg-feedback WEIGHT-FEEDBACK)))
  )
  (/ weighted u100)
  )
  )
)

;; Refresh and persist the trust score for a seller.
(define-private (refresh-trust-score (seller principal))
  (match (map-get? sellers { seller: seller })
    profile
      (let (
        (score (compute-trust-score
          (get completed-orders    profile)
          (get dispute-count       profile)
          (get dispute-lost-count  profile)
          (get total-speed-score   profile)
          (get speed-count         profile)
          (get total-feedback      profile)
          (get feedback-count      profile)))
        (suspended (< score SUSPENSION-THRESHOLD))
      )
      (map-set sellers { seller: seller }
        (merge profile {
          trust-score:  score,
          suspended:    suspended,
          last-updated: stacks-block-height
        })
      )
      )
    false  ;; seller not found - no-op
  )
)

;; ============================================================
;; Admin Functions
;; ============================================================

;; Add a moderator (owner only)
(define-public (add-moderator (moderator principal))
  (begin
    (asserts! (is-owner) ERR-NOT-AUTHORIZED)
    (map-set moderators { moderator: moderator } { active: true })
    (ok true)
  )
)

;; Remove a moderator (owner only)
(define-public (remove-moderator (moderator principal))
  (begin
    (asserts! (is-owner) ERR-NOT-AUTHORIZED)
    (map-set moderators { moderator: moderator } { active: false })
    (ok true)
  )
)

;; Manually override a seller suspension status (owner or mod only)
(define-public (set-seller-suspended (seller principal) (suspended bool))
  (begin
    (asserts! (or (is-owner) (is-moderator tx-sender)) ERR-NOT-AUTHORIZED)
    (match (map-get? sellers { seller: seller })
      profile
        (begin
          (map-set sellers { seller: seller }
            (merge profile { suspended: suspended, last-updated: stacks-block-height }))
          (ok true)
        )
      ERR-SELLER-NOT-FOUND
    )
  )
)

;; ============================================================
;; Seller Registration
;; ============================================================

(define-public (register-seller)
  (begin
    (asserts! (is-none (map-get? sellers { seller: tx-sender })) ERR-ALREADY-REGISTERED)
    (map-set sellers { seller: tx-sender }
      {
        registered-at:      stacks-block-height,
        total-orders:       u0,
        completed-orders:   u0,
        cancelled-orders:   u0,
        dispute-count:      u0,
        dispute-lost-count: u0,
        total-feedback:     u0,
        feedback-count:     u0,
        total-speed-score:  u0,
        speed-count:        u0,
        trust-score:        u50,
        suspended:          false,
        last-updated:       stacks-block-height
      }
    )
    (ok true)
  )
)

;; ============================================================
;; Order Lifecycle
;; ============================================================

;; Buyer places an order with a registered, unsuspended seller.
(define-public (place-order (seller principal))
  (let ((order-id (var-get next-order-id)))
    (asserts! (not (is-eq tx-sender seller)) ERR-SELF-REVIEW)
    (match (map-get? sellers { seller: seller })
      profile
        (begin
          (asserts! (not (get suspended profile)) ERR-SELLER-SUSPENDED)
          (map-set orders { order-id: order-id }
            {
              buyer:              tx-sender,
              seller:             seller,
              created-at:         stacks-block-height,
              shipped-at:         u0,
              completed-at:       u0,
              status:             STATUS-PENDING,
              dispute-reason:     "",
              dispute-raised-by:  none,
              dispute-resolution: "",
              reviewer:           none
            }
          )
          (map-set sellers { seller: seller }
            (merge profile { total-orders: (+ (get total-orders profile) u1) })
          )
          (var-set next-order-id (+ order-id u1))
          (ok order-id)
        )
      ERR-SELLER-NOT-FOUND
    )
  )
)

;; Seller marks an order as shipped.
(define-public (mark-shipped (order-id uint))
  (match (map-get? orders { order-id: order-id })
    order
      (begin
        (asserts! (is-eq tx-sender (get seller order)) ERR-NOT-AUTHORIZED)
        (asserts! (is-eq (get status order) STATUS-PENDING) ERR-INVALID-STATUS)
        (map-set orders { order-id: order-id }
          (merge order {
            shipped-at: stacks-block-height,
            status:     STATUS-SHIPPED
          })
        )
        (ok true)
      )
    ERR-ORDER-NOT-FOUND
  )
)

;; Buyer confirms receipt, completing the order and recording speed score.
(define-public (confirm-receipt (order-id uint))
  (match (map-get? orders { order-id: order-id })
    order
      (begin
        (asserts! (is-eq tx-sender (get buyer order)) ERR-NOT-AUTHORIZED)
        (asserts! (is-eq (get status order) STATUS-SHIPPED) ERR-INVALID-STATUS)
        (let (
          (seller     (get seller order))
          (speed-score (compute-speed-score (get created-at order) (get shipped-at order)))
        )
        (match (map-get? sellers { seller: seller })
          profile
            (begin
              (map-set orders { order-id: order-id }
                (merge order {
                  completed-at: stacks-block-height,
                  status:       STATUS-COMPLETED
                })
              )
              (map-set sellers { seller: seller }
                (merge profile {
                  completed-orders:  (+ (get completed-orders profile) u1),
                  total-speed-score: (+ (get total-speed-score profile) speed-score),
                  speed-count:       (+ (get speed-count profile) u1)
                })
              )
              (refresh-trust-score seller)
              (ok true)
            )
          ERR-SELLER-NOT-FOUND
        )
        )
      )
    ERR-ORDER-NOT-FOUND
  )
)

;; Seller or buyer may cancel a pending order.
(define-public (cancel-order (order-id uint))
  (match (map-get? orders { order-id: order-id })
    order
      (begin
        (asserts!
          (or (is-eq tx-sender (get buyer order))
              (is-eq tx-sender (get seller order)))
          ERR-NOT-AUTHORIZED)
        (asserts! (is-eq (get status order) STATUS-PENDING) ERR-INVALID-STATUS)
        (let ((seller (get seller order)))
          (match (map-get? sellers { seller: seller })
            profile
              (begin
                (map-set orders { order-id: order-id }
                  (merge order { status: STATUS-CANCELLED }))
                (map-set sellers { seller: seller }
                  (merge profile {
                    cancelled-orders: (+ (get cancelled-orders profile) u1)
                  })
                )
                (ok true)
              )
            ERR-SELLER-NOT-FOUND
          )
        )
      )
    ERR-ORDER-NOT-FOUND
  )
)

;; ============================================================
;; Disputes
;; ============================================================

;; Buyer or seller raises a dispute on a shipped order.
(define-public (raise-dispute (order-id uint) (reason (string-ascii 256)))
  (match (map-get? orders { order-id: order-id })
    order
      (begin
        (asserts!
          (or (is-eq tx-sender (get buyer order))
              (is-eq tx-sender (get seller order)))
          ERR-NOT-AUTHORIZED)
        (asserts! (is-eq (get status order) STATUS-SHIPPED) ERR-INVALID-STATUS)
        (asserts! (is-none (map-get? disputes { order-id: order-id })) ERR-DISPUTE-EXISTS)
        (let ((seller (get seller order)))
          (match (map-get? sellers { seller: seller })
            profile
              (begin
                (map-set orders { order-id: order-id }
                  (merge order {
                    status:            STATUS-DISPUTED,
                    dispute-reason:    reason,
                    dispute-raised-by: (some tx-sender)
                  })
                )
                (map-set disputes { order-id: order-id }
                  {
                    raised-by:   tx-sender,
                    raised-at:   stacks-block-height,
                    reason:      reason,
                    resolved:    false,
                    resolved-at: u0,
                    outcome:     ""
                  }
                )
                (map-set sellers { seller: seller }
                  (merge profile {
                    dispute-count: (+ (get dispute-count profile) u1)
                  })
                )
                (refresh-trust-score seller)
                (ok true)
              )
            ERR-SELLER-NOT-FOUND
          )
        )
      )
    ERR-ORDER-NOT-FOUND
  )
)

;; Moderator or owner resolves a dispute.
;; outcome: "seller-win" | "buyer-win" | "split"
(define-public (resolve-dispute
    (order-id uint)
    (outcome  (string-ascii 64))
    (notes    (string-ascii 256)))
  (begin
    (asserts! (or (is-owner) (is-moderator tx-sender)) ERR-NOT-AUTHORIZED)
    (match (map-get? orders { order-id: order-id })
      order
        (begin
          (asserts! (is-eq (get status order) STATUS-DISPUTED) ERR-INVALID-STATUS)
          (match (map-get? disputes { order-id: order-id })
            dispute
              (let ((seller (get seller order)))
                (match (map-get? sellers { seller: seller })
                  profile
                    (begin
                      (map-set disputes { order-id: order-id }
                        (merge dispute {
                          resolved:    true,
                          resolved-at: stacks-block-height,
                          outcome:     outcome
                        })
                      )
                      (map-set orders { order-id: order-id }
                        (merge order {
                          status:             STATUS-RESOLVED,
                          dispute-resolution: notes
                        })
                      )
                      ;; buyer-win: mark a lost dispute and count as completed
                      ;; seller-win / split: count as completed without extra penalty
                      (if (is-eq outcome "buyer-win")
                        (map-set sellers { seller: seller }
                          (merge profile {
                            dispute-lost-count: (+ (get dispute-lost-count profile) u1),
                            completed-orders:   (+ (get completed-orders profile) u1)
                          })
                        )
                        (map-set sellers { seller: seller }
                          (merge profile {
                            completed-orders: (+ (get completed-orders profile) u1)
                          })
                        )
                      )
                      (refresh-trust-score seller)
                      (ok true)
                    )
                  ERR-SELLER-NOT-FOUND
                )
              )
            ERR-NO-DISPUTE
          )
        )
      ERR-ORDER-NOT-FOUND
    )
  )
)

;; ============================================================
;; Feedback
;; ============================================================

;; Buyer submits a 1-5 star rating for a completed or resolved order.
;; Only one feedback submission is allowed per order.
(define-public (submit-feedback
    (order-id uint)
    (rating   uint)
    (comment  (string-ascii 512)))
  (begin
    (asserts! (and (>= rating u1) (<= rating u5)) ERR-INVALID-RATING)
    (match (map-get? orders { order-id: order-id })
      order
        (begin
          (asserts! (is-eq tx-sender (get buyer order)) ERR-NOT-AUTHORIZED)
          (asserts!
            (or (is-eq (get status order) STATUS-COMPLETED)
                (is-eq (get status order) STATUS-RESOLVED))
            ERR-ORDER-NOT-COMPLETE)
          (asserts! (is-none (get reviewer order)) ERR-ALREADY-REVIEWED)
          (let ((seller (get seller order)))
            (match (map-get? sellers { seller: seller })
              profile
                (begin
                  (map-set feedback { order-id: order-id }
                    {
                      rating:       rating,
                      comment:      comment,
                      submitted-at: stacks-block-height
                    }
                  )
                  (map-set orders { order-id: order-id }
                    (merge order { reviewer: (some tx-sender) })
                  )
                  (map-set sellers { seller: seller }
                    (merge profile {
                      total-feedback: (+ (get total-feedback profile) rating),
                      feedback-count: (+ (get feedback-count profile) u1)
                    })
                  )
                  (refresh-trust-score seller)
                  (ok true)
                )
              ERR-SELLER-NOT-FOUND
            )
          )
        )
      ERR-ORDER-NOT-FOUND
    )
  )
)

;; ============================================================
;; Read-Only Functions
;; ============================================================

;; Get full seller profile
(define-read-only (get-seller-profile (seller principal))
  (map-get? sellers { seller: seller })
)

;; Get trust score only
(define-read-only (get-trust-score (seller principal))
  (match (map-get? sellers { seller: seller })
    profile (ok (get trust-score profile))
    ERR-SELLER-NOT-FOUND
  )
)

;; Get order details
(define-read-only (get-order (order-id uint))
  (map-get? orders { order-id: order-id })
)

;; Get feedback for an order
(define-read-only (get-feedback (order-id uint))
  (map-get? feedback { order-id: order-id })
)

;; Get dispute details
(define-read-only (get-dispute (order-id uint))
  (map-get? disputes { order-id: order-id })
)

;; Returns true when a seller is not suspended, has a meaningful trust score,
;; and has enough completed orders to be considered credible.
(define-read-only (is-seller-trusted (seller principal))
  (match (map-get? sellers { seller: seller })
    profile
      (ok (and
        (not (get suspended profile))
        (>= (get trust-score profile) SUSPENSION-THRESHOLD)
        (>= (get completed-orders profile) MIN-ORDERS-FOR-SCORE)
      ))
    ERR-SELLER-NOT-FOUND
  )
)

;; Get the next order ID (useful for off-chain indexing)
(define-read-only (get-next-order-id)
  (var-get next-order-id)
)

;; Compute a hypothetical trust score without touching state.
;; Useful for simulating what a seller score would look like.
(define-read-only (preview-trust-score
    (completed-orders   uint)
    (dispute-count      uint)
    (dispute-lost-count uint)
    (total-speed-score  uint)
    (speed-count        uint)
    (total-feedback     uint)
    (feedback-count     uint))
  (compute-trust-score
    completed-orders
    dispute-count
    dispute-lost-count
    total-speed-score
    speed-count
    total-feedback
    feedback-count)
)
