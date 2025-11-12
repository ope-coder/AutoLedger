;; AutoLedger - Autonomous Recurring Bookkeeping Protocol
;; Self-executing financial record and transfer system

;; System errors
(define-constant FAIL-PERMISSION (err u4001))
(define-constant FAIL-BALANCE (err u4002))
(define-constant FAIL-ENTRY-NOT-FOUND (err u4003))
(define-constant FAIL-ENTRY-DUPLICATE (err u4004))
(define-constant FAIL-SUM-INVALID (err u4005))
(define-constant FAIL-CYCLE-INVALID (err u4006))
(define-constant FAIL-NOT-PROCESSABLE (err u4007))
(define-constant FAIL-ENTRY-DISABLED (err u4008))
(define-constant FAIL-PAYEE-INVALID (err u4009))

;; System controller
(define-constant SYSTEM-CONTROLLER tx-sender)

;; Entry mode constants
(define-constant MODE-ACTIVE u1)
(define-constant MODE-SUSPENDED u2)
(define-constant MODE-DISABLED u3)

;; Minimum cycle duration
(define-constant MIN-CYCLE u144)

;; Storage maps
(define-map ledger-entries
  { entry-id: uint }
  {
    originator: principal,
    payee: principal,
    sum: uint,
    cycle-duration: uint,
    next-process: uint,
    entry-mode: uint,
    sum-processed: uint,
    process-cycles: uint,
    entry-timestamp: uint
  }
)

;; Originator entry tracking
(define-map originator-entries
  { originator: principal }
  { entry-ids: (list 100 uint) }
)

;; Entry sequence counter
(define-data-var entry-sequence uint u0)

;; Processing levy (basis points)
(define-data-var processing-levy uint u50)

;; System fund pool
(define-data-var fund-pool uint u0)

;; Event emitters
(define-private (emit-entry-created (id uint) (originator principal) (payee principal) (sum uint))
  (print {
    event: "entry-created",
    entry-id: id,
    originator: originator,
    payee: payee,
    sum: sum,
    block-height: block-height
  })
)

(define-private (emit-entry-processed (id uint) (sum uint))
  (print {
    event: "entry-processed",
    entry-id: id,
    sum: sum,
    block-height: block-height
  })
)

;; Read operations
(define-read-only (fetch-entry (entry-id uint))
  (map-get? ledger-entries { entry-id: entry-id })
)

(define-read-only (fetch-originator-entries (originator principal))
  (default-to { entry-ids: (list) } (map-get? originator-entries { originator: originator }))
)

(define-read-only (fetch-entry-sequence)
  (var-get entry-sequence)
)

(define-read-only (fetch-processing-levy)
  (var-get processing-levy)
)

(define-read-only (fetch-fund-pool)
  (var-get fund-pool)
)

(define-read-only (check-entry-processable (entry-id uint))
  (match (map-get? ledger-entries { entry-id: entry-id })
    entry-record
    (and
      (is-eq (get entry-mode entry-record) MODE-ACTIVE)
      (>= block-height (get next-process entry-record))
    )
    false
  )
)

;; Helper operations
(define-private (calculate-levy (sum uint))
  (/ (* sum (var-get processing-levy)) u10000)
)

(define-private (catalog-entry (originator principal) (entry-id uint))
  (let
    (
      (existing-entries (get entry-ids (fetch-originator-entries originator)))
      (augmented-entries (unwrap-panic (as-max-len? (append existing-entries entry-id) u100)))
    )
    (map-set originator-entries { originator: originator } { entry-ids: augmented-entries })
  )
)

;; Transaction functions

;; Register new ledger entry
(define-public (register-entry (payee principal) (sum uint) (cycle-duration uint))
  (let
    (
      (entry-id (+ (var-get entry-sequence) u1))
      (levy (calculate-levy sum))
      (aggregate-sum (+ sum levy))
    )
    ;; Validation
    (asserts! (> sum u0) FAIL-SUM-INVALID)
    (asserts! (>= cycle-duration MIN-CYCLE) FAIL-CYCLE-INVALID)
    (asserts! (not (is-eq payee tx-sender)) FAIL-PAYEE-INVALID)
    (asserts! (>= (stx-get-balance tx-sender) aggregate-sum) FAIL-BALANCE)
    
    ;; Initial transfer
    (try! (stx-transfer? aggregate-sum tx-sender (as-contract tx-sender)))
    
    ;; Deliver to payee
    (try! (as-contract (stx-transfer? sum tx-sender payee)))
    
    ;; Accumulate levy
    (var-set fund-pool (+ (var-get fund-pool) levy))
    
    ;; Register entry
    (map-set ledger-entries
      { entry-id: entry-id }
      {
        originator: tx-sender,
        payee: payee,
        sum: sum,
        cycle-duration: cycle-duration,
        next-process: (+ block-height cycle-duration),
        entry-mode: MODE-ACTIVE,
        sum-processed: sum,
        process-cycles: u1,
        entry-timestamp: block-height
      }
    )
    
    ;; Catalog for originator
    (catalog-entry tx-sender entry-id)
    
    ;; Advance sequence
    (var-set entry-sequence entry-id)
    
    ;; Emit event
    (emit-entry-created entry-id tx-sender payee sum)
    
    (ok entry-id)
  )
)

;; Process due entry
(define-public (process-entry (entry-id uint))
  (let
    (
      (entry-record (unwrap! (map-get? ledger-entries { entry-id: entry-id }) FAIL-ENTRY-NOT-FOUND))
      (originator (get originator entry-record))
      (payee (get payee entry-record))
      (sum (get sum entry-record))
      (cycle-duration (get cycle-duration entry-record))
      (levy (calculate-levy sum))
      (aggregate-sum (+ sum levy))
    )
    ;; Validation
    (asserts! (is-eq (get entry-mode entry-record) MODE-ACTIVE) FAIL-ENTRY-DISABLED)
    (asserts! (>= block-height (get next-process entry-record)) FAIL-NOT-PROCESSABLE)
    (asserts! (>= (stx-get-balance originator) aggregate-sum) FAIL-BALANCE)
    
    ;; Collect from originator
    (try! (stx-transfer? aggregate-sum originator (as-contract tx-sender)))
    
    ;; Deliver to payee
    (try! (as-contract (stx-transfer? sum tx-sender payee)))
    
    ;; Accumulate levy
    (var-set fund-pool (+ (var-get fund-pool) levy))
    
    ;; Update entry
    (map-set ledger-entries
      { entry-id: entry-id }
      (merge entry-record
        {
          next-process: (+ block-height cycle-duration),
          sum-processed: (+ (get sum-processed entry-record) sum),
          process-cycles: (+ (get process-cycles entry-record) u1)
        }
      )
    )
    
    ;; Emit event
    (emit-entry-processed entry-id sum)
    
    (ok true)
  )
)

;; Disable entry
(define-public (disable-entry (entry-id uint))
  (let
    (
      (entry-record (unwrap! (map-get? ledger-entries { entry-id: entry-id }) FAIL-ENTRY-NOT-FOUND))
    )
    (asserts! (is-eq tx-sender (get originator entry-record)) FAIL-PERMISSION)
    (asserts! (not (is-eq (get entry-mode entry-record) MODE-DISABLED)) FAIL-ENTRY-DISABLED)
    
    (map-set ledger-entries
      { entry-id: entry-id }
      (merge entry-record { entry-mode: MODE-DISABLED })
    )
    
    (ok true)
  )
)

;; Suspend entry
(define-public (suspend-entry (entry-id uint))
  (let
    (
      (entry-record (unwrap! (map-get? ledger-entries { entry-id: entry-id }) FAIL-ENTRY-NOT-FOUND))
    )
    (asserts! (is-eq tx-sender (get originator entry-record)) FAIL-PERMISSION)
    (asserts! (is-eq (get entry-mode entry-record) MODE-ACTIVE) FAIL-ENTRY-DISABLED)
    
    (map-set ledger-entries
      { entry-id: entry-id }
      (merge entry-record { entry-mode: MODE-SUSPENDED })
    )
    
    (ok true)
  )
)

;; Reactivate entry
(define-public (reactivate-entry (entry-id uint))
  (let
    (
      (entry-record (unwrap! (map-get? ledger-entries { entry-id: entry-id }) FAIL-ENTRY-NOT-FOUND))
      (cycle-duration (get cycle-duration entry-record))
    )
    (asserts! (is-eq tx-sender (get originator entry-record)) FAIL-PERMISSION)
    (asserts! (is-eq (get entry-mode entry-record) MODE-SUSPENDED) FAIL-ENTRY-NOT-FOUND)
    
    (map-set ledger-entries
      { entry-id: entry-id }
      (merge entry-record 
        { 
          entry-mode: MODE-ACTIVE,
          next-process: (+ block-height cycle-duration)
        }
      )
    )
    
    (ok true)
  )
)

;; Administrative operations

;; Modify processing levy
(define-public (modify-processing-levy (new-levy uint))
  (begin
    (asserts! (is-eq tx-sender SYSTEM-CONTROLLER) FAIL-PERMISSION)
    (asserts! (<= new-levy u1000) FAIL-SUM-INVALID)
    (var-set processing-levy new-levy)
    (ok true)
  )
)

;; Extract from fund pool
(define-public (extract-funds (sum uint))
  (begin
    (asserts! (is-eq tx-sender SYSTEM-CONTROLLER) FAIL-PERMISSION)
    (asserts! (<= sum (var-get fund-pool)) FAIL-BALANCE)
    
    (try! (as-contract (stx-transfer? sum tx-sender SYSTEM-CONTROLLER)))
    (var-set fund-pool (- (var-get fund-pool) sum))
    
    (ok true)
  )
)

;; Batch process entries
(define-public (batch-process-entries (entry-ids (list 20 uint)))
  (let
    (
      (outcomes (map process-entry entry-ids))
    )
    (ok outcomes)
  )
)