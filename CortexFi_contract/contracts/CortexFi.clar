;; CortexFi - Synthetic Asset Contract for Neurotechnology Sector Exposure
;; Allows users to mint synthetic neurotech index tokens (cNEURO) backed by STX collateral.
;; Implements collateralization, liquidation, price oracle integration, and governance.

;; ============================================================
;; CONSTANTS
;; ============================================================

(define-constant CONTRACT-OWNER tx-sender)

;; Error codes
(define-constant ERR-NOT-AUTHORIZED        (err u100))
(define-constant ERR-PAUSED                (err u101))
(define-constant ERR-INVALID-AMOUNT        (err u102))
(define-constant ERR-INSUFFICIENT-BALANCE  (err u103))
(define-constant ERR-VAULT-NOT-FOUND       (err u104))
(define-constant ERR-UNDERCOLLATERALIZED   (err u105))
(define-constant ERR-OVERCOLLATERALIZED    (err u106))
(define-constant ERR-ORACLE-STALE          (err u107))
(define-constant ERR-LIQUIDATION-BLOCKED   (err u108))
(define-constant ERR-ZERO-PRICE            (err u109))
(define-constant ERR-ALREADY-EXISTS        (err u110))
(define-constant ERR-BELOW-MIN-COLLATERAL  (err u111))
(define-constant ERR-TRANSFER-FAILED       (err u112))
(define-constant ERR-INVALID-PARAM         (err u113))

;; Precision / scaling factors
(define-constant PRECISION u1000000)          ;; 6 decimal places
(define-constant PERCENT-DENOM u10000)        ;; basis points (100.00% = 10000)

;; Default protocol parameters (can be updated by governance)
(define-constant DEFAULT-MIN-COLLATERAL-RATIO u15000) ;; 150.00% in basis points
(define-constant DEFAULT-LIQ-THRESHOLD       u13000)  ;; 130.00% -- liquidation trigger
(define-constant DEFAULT-LIQ-PENALTY         u1000)   ;; 10.00% liquidation penalty
(define-constant DEFAULT-STABILITY-FEE       u200)    ;; 2.00% annual stability fee (in bps)
(define-constant DEFAULT-MINT-FEE            u50)     ;; 0.50% mint fee
(define-constant DEFAULT-REDEEM-FEE          u50)     ;; 0.50% redeem fee
(define-constant ORACLE-STALENESS-BLOCKS     u144)    ;; ~24 hours at 10-min blocks
(define-constant MAX-ORACLE-PRICE            u1000000000000) ;; sanity cap

;; ============================================================
;; FUNGIBLE TOKEN - cNEURO synthetic token
;; ============================================================

(define-fungible-token cNEURO)

;; ============================================================
;; DATA VARS
;; ============================================================

(define-data-var contract-paused bool false)
(define-data-var total-collateral-locked uint u0)        ;; in micro-STX
(define-data-var total-cneuro-minted uint u0)            ;; in cNEURO units (PRECISION-scaled)
(define-data-var accumulated-fees uint u0)               ;; protocol fees in micro-STX
(define-data-var vault-nonce uint u0)                    ;; increments for each new vault

;; Protocol parameters
(define-data-var min-collateral-ratio uint DEFAULT-MIN-COLLATERAL-RATIO)
(define-data-var liq-threshold uint DEFAULT-LIQ-THRESHOLD)
(define-data-var liq-penalty uint DEFAULT-LIQ-PENALTY)
(define-data-var stability-fee-bps uint DEFAULT-STABILITY-FEE)
(define-data-var mint-fee-bps uint DEFAULT-MINT-FEE)
(define-data-var redeem-fee-bps uint DEFAULT-REDEEM-FEE)

;; Oracle
(define-data-var oracle-price uint u0)                   ;; STX price in USD, PRECISION-scaled
(define-data-var oracle-neuro-price uint u0)             ;; cNEURO index price in USD, PRECISION-scaled
(define-data-var oracle-last-update uint u0)             ;; stacks-block-height of last oracle update
(define-data-var oracle-provider principal CONTRACT-OWNER)

;; Governance
(define-data-var governance-token-threshold uint u1000000) ;; min governance tokens to propose
(define-data-var pending-governor (optional principal) none)
(define-data-var governor principal CONTRACT-OWNER)

;; ============================================================
;; DATA MAPS
;; ============================================================

;; Per-vault storage
(define-map vaults
  { vault-id: uint }
  {
    owner: principal,
    collateral: uint,        ;; micro-STX deposited
    debt: uint,              ;; cNEURO minted, PRECISION-scaled
    last-fee-block: uint,    ;; block of last stability-fee accrual
    created-at: uint
  }
)

;; Owner -> list of vault IDs (up to 10 vaults per user)
(define-map owner-vaults
  { owner: principal }
  { vault-ids: (list 10 uint) }
)

;; Balances of governance tokens (GOV)
(define-map gov-balances
  { holder: principal }
  { balance: uint }
)

;; Whitelist of approved oracle updaters
(define-map oracle-updaters
  { updater: principal }
  { approved: bool }
)

;; ============================================================
;; READ-ONLY HELPERS
;; ============================================================

(define-read-only (is-paused)
  (var-get contract-paused)
)

(define-read-only (get-governor)
  (var-get governor)
)

(define-read-only (get-oracle-prices)
  {
    stx-usd: (var-get oracle-price),
    neuro-usd: (var-get oracle-neuro-price),
    last-update: (var-get oracle-last-update)
  }
)

(define-read-only (get-protocol-params)
  {
    min-collateral-ratio: (var-get min-collateral-ratio),
    liq-threshold: (var-get liq-threshold),
    liq-penalty: (var-get liq-penalty),
    stability-fee-bps: (var-get stability-fee-bps),
    mint-fee-bps: (var-get mint-fee-bps),
    redeem-fee-bps: (var-get redeem-fee-bps)
  }
)

(define-read-only (get-vault (vault-id uint))
  (map-get? vaults { vault-id: vault-id })
)

(define-read-only (get-owner-vaults (owner principal))
  (map-get? owner-vaults { owner: owner })
)

(define-read-only (get-cneuro-balance (holder principal))
  (ft-get-balance cNEURO holder)
)

(define-read-only (get-gov-balance (holder principal))
  (default-to u0 (get balance (map-get? gov-balances { holder: holder })))
)

(define-read-only (get-total-collateral)
  (var-get total-collateral-locked)
)

(define-read-only (get-total-minted)
  (var-get total-cneuro-minted)
)

(define-read-only (get-accumulated-fees)
  (var-get accumulated-fees)
)

;; Compute the USD value of STX collateral (PRECISION-scaled)
(define-read-only (collateral-usd-value (collateral-ustx uint))
  (let
    (
      (stx-price (var-get oracle-price))
    )
    ;; collateral in micro-STX, price in USD*PRECISION per STX
    ;; value = (collateral / 1e6) * (price / PRECISION) * PRECISION
    ;;       = collateral * price / 1e6
    (/ (* collateral-ustx stx-price) PRECISION)
  )
)

;; Compute the USD value of cNEURO debt (PRECISION-scaled)
(define-read-only (debt-usd-value (debt-cneuro uint))
  (let
    (
      (neuro-price (var-get oracle-neuro-price))
    )
    (/ (* debt-cneuro neuro-price) PRECISION)
  )
)

;; Compute the collateralization ratio of a vault in basis points
;; Returns (some ratio-bps) or none if debt is zero
(define-read-only (vault-collateral-ratio (vault-id uint))
  (match (map-get? vaults { vault-id: vault-id })
    vault
      (let
        (
          (coll-usd (collateral-usd-value (get collateral vault)))
          (debt-usd (debt-usd-value (get debt vault)))
        )
        (if (is-eq debt-usd u0)
          none
          (some (/ (* coll-usd PERCENT-DENOM) debt-usd))
        )
      )
    none
  )
)

;; Is the vault eligible for liquidation?
(define-read-only (is-liquidatable (vault-id uint))
  (match (vault-collateral-ratio vault-id)
    ratio (< ratio (var-get liq-threshold))
    false
  )
)

;; Accrued stability fee for a vault (in cNEURO units)
;; Simple per-block linear approximation
(define-read-only (accrued-fee (vault-id uint))
  (match (map-get? vaults { vault-id: vault-id })
    vault
      (let
        (
          (blocks-elapsed (- stacks-block-height (get last-fee-block vault)))
          ;; annual fee expressed in bps over ~52560 blocks per year (6 blocks/hr * 24 * 365)
          (blocks-per-year u52560)
          (fee-bps (var-get stability-fee-bps))
          ;; fee = debt * fee_bps/10000 * blocks_elapsed/blocks_per_year
          (fee (/ (* (/ (* (get debt vault) fee-bps) PERCENT-DENOM) blocks-elapsed) blocks-per-year))
        )
        fee
      )
    u0
  )
)

;; ============================================================
;; ORACLE MANAGEMENT
;; ============================================================

;; Approve or revoke an oracle updater (governor only)
(define-public (set-oracle-updater (updater principal) (approved bool))
  (begin
    (asserts! (is-eq tx-sender (var-get governor)) ERR-NOT-AUTHORIZED)
    (map-set oracle-updaters { updater: updater } { approved: approved })
    (ok true)
  )
)

;; Update both oracle prices atomically
(define-public (update-oracle (stx-usd uint) (neuro-usd uint))
  (begin
    (asserts!
      (or
        (is-eq tx-sender (var-get governor))
        (is-eq tx-sender (var-get oracle-provider))
        (default-to false (get approved (map-get? oracle-updaters { updater: tx-sender })))
      )
      ERR-NOT-AUTHORIZED
    )
    (asserts! (> stx-usd u0) ERR-ZERO-PRICE)
    (asserts! (> neuro-usd u0) ERR-ZERO-PRICE)
    (asserts! (<= stx-usd MAX-ORACLE-PRICE) ERR-INVALID-PARAM)
    (asserts! (<= neuro-usd MAX-ORACLE-PRICE) ERR-INVALID-PARAM)
    (var-set oracle-price stx-usd)
    (var-set oracle-neuro-price neuro-usd)
    (var-set oracle-last-update stacks-block-height)
    (ok true)
  )
)

;; Change the designated oracle provider (governor only)
(define-public (set-oracle-provider (provider principal))
  (begin
    (asserts! (is-eq tx-sender (var-get governor)) ERR-NOT-AUTHORIZED)
    (var-set oracle-provider provider)
    (ok true)
  )
)

;; ============================================================
;; PRIVATE ORACLE FRESHNESS CHECK
;; ============================================================

(define-private (assert-oracle-fresh)
  (begin
    (asserts! (> (var-get oracle-last-update) u0) ERR-ORACLE-STALE)
    (asserts!
      (<= (- stacks-block-height (var-get oracle-last-update)) ORACLE-STALENESS-BLOCKS)
      ERR-ORACLE-STALE
    )
    (ok true)
  )
)

;; ============================================================
;; VAULT OPERATIONS
;; ============================================================

;; Open a new vault and deposit STX collateral
(define-public (open-vault (collateral-amount uint))
  (let
    (
      (vault-id (+ (var-get vault-nonce) u1))
      (owner tx-sender)
      (existing (map-get? owner-vaults { owner: owner }))
      (current-ids (default-to (list) (get vault-ids existing)))
    )
    (asserts! (not (var-get contract-paused)) ERR-PAUSED)
    (asserts! (> collateral-amount u0) ERR-INVALID-AMOUNT)
    (asserts! (< (len current-ids) u10) ERR-ALREADY-EXISTS)
    ;; Transfer STX from sender to contract
    (try! (stx-transfer? collateral-amount owner (as-contract tx-sender)))
    ;; Store vault
    (map-set vaults
      { vault-id: vault-id }
      {
        owner: owner,
        collateral: collateral-amount,
        debt: u0,
        last-fee-block: stacks-block-height,
        created-at: stacks-block-height
      }
    )
    ;; Update owner index
    (map-set owner-vaults
      { owner: owner }
      { vault-ids: (unwrap-panic (as-max-len? (append current-ids vault-id) u10)) }
    )
    ;; Update global collateral counter and nonce
    (var-set total-collateral-locked (+ (var-get total-collateral-locked) collateral-amount))
    (var-set vault-nonce vault-id)
    (ok vault-id)
  )
)

;; Deposit additional collateral into an existing vault
(define-public (deposit-collateral (vault-id uint) (amount uint))
  (let
    (
      (vault (unwrap! (map-get? vaults { vault-id: vault-id }) ERR-VAULT-NOT-FOUND))
    )
    (asserts! (not (var-get contract-paused)) ERR-PAUSED)
    (asserts! (is-eq tx-sender (get owner vault)) ERR-NOT-AUTHORIZED)
    (asserts! (> amount u0) ERR-INVALID-AMOUNT)
    (try! (stx-transfer? amount tx-sender (as-contract tx-sender)))
    (map-set vaults
      { vault-id: vault-id }
      (merge vault { collateral: (+ (get collateral vault) amount) })
    )
    (var-set total-collateral-locked (+ (var-get total-collateral-locked) amount))
    (ok true)
  )
)

;; Withdraw excess collateral from a vault
(define-public (withdraw-collateral (vault-id uint) (amount uint))
  (let
    (
      (vault (unwrap! (map-get? vaults { vault-id: vault-id }) ERR-VAULT-NOT-FOUND))
      (new-collateral (- (get collateral vault) amount))
      (debt-with-fee (+ (get debt vault) (accrued-fee vault-id)))
      (min-ratio (var-get min-collateral-ratio))
    )
    (asserts! (not (var-get contract-paused)) ERR-PAUSED)
    (asserts! (is-eq tx-sender (get owner vault)) ERR-NOT-AUTHORIZED)
    (asserts! (> amount u0) ERR-INVALID-AMOUNT)
    (asserts! (>= (get collateral vault) amount) ERR-INSUFFICIENT-BALANCE)
    ;; If there is debt, ensure we remain above minimum collateral ratio
    (if (> debt-with-fee u0)
      (let
        (
          (new-coll-usd (collateral-usd-value new-collateral))
          (debt-usd (debt-usd-value debt-with-fee))
          (new-ratio (/ (* new-coll-usd PERCENT-DENOM) debt-usd))
        )
        (asserts! (>= new-ratio min-ratio) ERR-UNDERCOLLATERALIZED)
        true
      )
      true
    )
    (try! (as-contract (stx-transfer? amount tx-sender (get owner vault))))
    (map-set vaults
      { vault-id: vault-id }
      (merge vault { collateral: new-collateral })
    )
    (var-set total-collateral-locked (- (var-get total-collateral-locked) amount))
    (ok true)
  )
)

;; Mint cNEURO against a vault's collateral
(define-public (mint-cneuro (vault-id uint) (amount uint))
  (let
    (
      (vault (unwrap! (map-get? vaults { vault-id: vault-id }) ERR-VAULT-NOT-FOUND))
      (fee (/ (* amount (var-get mint-fee-bps)) PERCENT-DENOM))
      (net-amount (- amount fee))
      (new-debt (+ (get debt vault) (accrued-fee vault-id) amount))
      (min-ratio (var-get min-collateral-ratio))
      (coll-usd (collateral-usd-value (get collateral vault)))
      (debt-usd (debt-usd-value new-debt))
    )
    (asserts! (not (var-get contract-paused)) ERR-PAUSED)
    (asserts! (is-eq tx-sender (get owner vault)) ERR-NOT-AUTHORIZED)
    (asserts! (> amount u0) ERR-INVALID-AMOUNT)
    (try! (assert-oracle-fresh))
    (asserts! (> debt-usd u0) ERR-ZERO-PRICE)
    ;; Check collateralization after minting
    (asserts!
      (>= (/ (* coll-usd PERCENT-DENOM) debt-usd) min-ratio)
      ERR-UNDERCOLLATERALIZED
    )
    ;; Mint net amount to vault owner
    (try! (ft-mint? cNEURO net-amount tx-sender))
    ;; Mint fee tokens to contract (protocol treasury)
    (if (> fee u0)
      (try! (ft-mint? cNEURO fee (as-contract tx-sender)))
      true
    )
    ;; Update vault debt and fee-block
    (map-set vaults
      { vault-id: vault-id }
      (merge vault
        {
          debt: new-debt,
          last-fee-block: stacks-block-height
        }
      )
    )
    (var-set total-cneuro-minted (+ (var-get total-cneuro-minted) amount))
    (ok net-amount)
  )
)

;; Repay cNEURO debt to reduce vault debt
(define-public (repay-cneuro (vault-id uint) (amount uint))
  (let
    (
      (vault (unwrap! (map-get? vaults { vault-id: vault-id }) ERR-VAULT-NOT-FOUND))
      (fee-owed (accrued-fee vault-id))
      (total-debt (+ (get debt vault) fee-owed))
      (repay-amount (if (> amount total-debt) total-debt amount))
      (new-debt (- total-debt repay-amount))
    )
    (asserts! (not (var-get contract-paused)) ERR-PAUSED)
    (asserts! (is-eq tx-sender (get owner vault)) ERR-NOT-AUTHORIZED)
    (asserts! (> amount u0) ERR-INVALID-AMOUNT)
    (asserts! (>= (ft-get-balance cNEURO tx-sender) repay-amount) ERR-INSUFFICIENT-BALANCE)
    ;; Burn the repaid cNEURO
    (try! (ft-burn? cNEURO repay-amount tx-sender))
    ;; Update vault
    (map-set vaults
      { vault-id: vault-id }
      (merge vault
        {
          debt: new-debt,
          last-fee-block: stacks-block-height
        }
      )
    )
    (var-set total-cneuro-minted
      (if (>= (var-get total-cneuro-minted) repay-amount)
        (- (var-get total-cneuro-minted) repay-amount)
        u0
      )
    )
    (ok repay-amount)
  )
)

;; Close a vault -- repay all debt and reclaim collateral
(define-public (close-vault (vault-id uint))
  (let
    (
      (vault (unwrap! (map-get? vaults { vault-id: vault-id }) ERR-VAULT-NOT-FOUND))
      (fee-owed (accrued-fee vault-id))
      (total-debt (+ (get debt vault) fee-owed))
      (owner (get owner vault))
      (collateral (get collateral vault))
    )
    (asserts! (not (var-get contract-paused)) ERR-PAUSED)
    (asserts! (is-eq tx-sender owner) ERR-NOT-AUTHORIZED)
    ;; If there is outstanding debt, burn it
    (if (> total-debt u0)
      (begin
        (asserts! (>= (ft-get-balance cNEURO tx-sender) total-debt) ERR-INSUFFICIENT-BALANCE)
        (try! (ft-burn? cNEURO total-debt tx-sender))
        (var-set total-cneuro-minted
          (if (>= (var-get total-cneuro-minted) total-debt)
            (- (var-get total-cneuro-minted) total-debt)
            u0
          )
        )
      )
      true
    )
    ;; Return collateral
    (if (> collateral u0)
      (begin
        (try! (as-contract (stx-transfer? collateral tx-sender owner)))
        (var-set total-collateral-locked
          (if (>= (var-get total-collateral-locked) collateral)
            (- (var-get total-collateral-locked) collateral)
            u0
          )
        )
      )
      true
    )
    ;; Delete vault record
    (map-delete vaults { vault-id: vault-id })
    (ok true)
  )
)

;; ============================================================
;; LIQUIDATION
;; ============================================================

;; Liquidate an undercollateralized vault
;; Liquidator provides cNEURO to cover debt, receives collateral + bonus
(define-public (liquidate (vault-id uint))
  (let
    (
      (vault (unwrap! (map-get? vaults { vault-id: vault-id }) ERR-VAULT-NOT-FOUND))
      (fee-owed (accrued-fee vault-id))
      (total-debt (+ (get debt vault) fee-owed))
      (collateral (get collateral vault))
      (penalty-bps (var-get liq-penalty))
      ;; Collateral to cover debt at current oracle prices
      (debt-usd (debt-usd-value total-debt))
      (stx-price (var-get oracle-price))
      ;; Amount of STX collateral equivalent to debt in USD
      (debt-in-stx (/ (* debt-usd PRECISION) stx-price))
      ;; Bonus collateral for the liquidator
      (bonus (/ (* debt-in-stx penalty-bps) PERCENT-DENOM))
      (total-payout (+ debt-in-stx bonus))
      ;; Clamp payout to actual collateral
      (actual-payout (if (> total-payout collateral) collateral total-payout))
      (remaining-collateral (- collateral actual-payout))
      (owner (get owner vault))
    )
    (asserts! (not (var-get contract-paused)) ERR-PAUSED)
    (try! (assert-oracle-fresh))
    (asserts! (is-liquidatable vault-id) ERR-LIQUIDATION-BLOCKED)
    (asserts! (>= (ft-get-balance cNEURO tx-sender) total-debt) ERR-INSUFFICIENT-BALANCE)
    ;; Burn the debt cNEURO from liquidator
    (try! (ft-burn? cNEURO total-debt tx-sender))
    ;; Transfer collateral payout to liquidator
    (try! (as-contract (stx-transfer? actual-payout tx-sender tx-sender)))
    ;; Return any remaining collateral to vault owner
    (if (> remaining-collateral u0)
      (try! (as-contract (stx-transfer? remaining-collateral tx-sender owner)))
      true
    )
    ;; Update global counters
    (var-set total-collateral-locked
      (if (>= (var-get total-collateral-locked) collateral)
        (- (var-get total-collateral-locked) collateral)
        u0
      )
    )
    (var-set total-cneuro-minted
      (if (>= (var-get total-cneuro-minted) total-debt)
        (- (var-get total-cneuro-minted) total-debt)
        u0
      )
    )
    ;; Delete the vault
    (map-delete vaults { vault-id: vault-id })
    (ok { payout: actual-payout, remaining: remaining-collateral })
  )
)

;; ============================================================
;; cNEURO TOKEN TRANSFERS
;; ============================================================

(define-public (transfer-cneuro (amount uint) (sender principal) (recipient principal) (memo (optional (buff 34))))
  (begin
    (asserts! (not (var-get contract-paused)) ERR-PAUSED)
    (asserts! (is-eq tx-sender sender) ERR-NOT-AUTHORIZED)
    (asserts! (> amount u0) ERR-INVALID-AMOUNT)
    (try! (ft-transfer? cNEURO amount sender recipient))
    (match memo data (print data) 0x)
    (ok true)
  )
)

;; ============================================================
;; GOVERNANCE
;; ============================================================

;; Distribute initial governance tokens (governor only, one-time setup helper)
(define-public (distribute-gov-tokens (recipient principal) (amount uint))
  (begin
    (asserts! (is-eq tx-sender (var-get governor)) ERR-NOT-AUTHORIZED)
    (asserts! (> amount u0) ERR-INVALID-AMOUNT)
    (let
      (
        (current (get-gov-balance recipient))
      )
      (map-set gov-balances { holder: recipient } { balance: (+ current amount) })
      (ok true)
    )
  )
)

;; Transfer governance token balance
(define-public (transfer-gov (amount uint) (recipient principal))
  (let
    (
      (sender-balance (get-gov-balance tx-sender))
    )
    (asserts! (>= sender-balance amount) ERR-INSUFFICIENT-BALANCE)
    (asserts! (> amount u0) ERR-INVALID-AMOUNT)
    (map-set gov-balances { holder: tx-sender } { balance: (- sender-balance amount) })
    (map-set gov-balances { holder: recipient } { balance: (+ (get-gov-balance recipient) amount) })
    (ok true)
  )
)

;; Propose new governor (requires governance token threshold)
(define-public (propose-governor (candidate principal))
  (begin
    (asserts! (>= (get-gov-balance tx-sender) (var-get governance-token-threshold)) ERR-NOT-AUTHORIZED)
    (var-set pending-governor (some candidate))
    (ok true)
  )
)

;; Accept governorship (pending governor must call this)
(define-public (accept-governance)
  (let
    (
      (candidate (unwrap! (var-get pending-governor) ERR-NOT-AUTHORIZED))
    )
    (asserts! (is-eq tx-sender candidate) ERR-NOT-AUTHORIZED)
    (var-set governor candidate)
    (var-set pending-governor none)
    (ok true)
  )
)

;; Update protocol parameters (governor only)
(define-public (set-min-collateral-ratio (new-ratio uint))
  (begin
    (asserts! (is-eq tx-sender (var-get governor)) ERR-NOT-AUTHORIZED)
    (asserts! (> new-ratio (var-get liq-threshold)) ERR-INVALID-PARAM)
    (var-set min-collateral-ratio new-ratio)
    (ok true)
  )
)

(define-public (set-liq-threshold (new-threshold uint))
  (begin
    (asserts! (is-eq tx-sender (var-get governor)) ERR-NOT-AUTHORIZED)
    (asserts! (< new-threshold (var-get min-collateral-ratio)) ERR-INVALID-PARAM)
    (asserts! (> new-threshold PERCENT-DENOM) ERR-INVALID-PARAM) ;; must be >100%
    (var-set liq-threshold new-threshold)
    (ok true)
  )
)

(define-public (set-liq-penalty (new-penalty uint))
  (begin
    (asserts! (is-eq tx-sender (var-get governor)) ERR-NOT-AUTHORIZED)
    (asserts! (<= new-penalty u3000) ERR-INVALID-PARAM) ;; max 30%
    (var-set liq-penalty new-penalty)
    (ok true)
  )
)

(define-public (set-stability-fee (new-fee-bps uint))
  (begin
    (asserts! (is-eq tx-sender (var-get governor)) ERR-NOT-AUTHORIZED)
    (asserts! (<= new-fee-bps u2000) ERR-INVALID-PARAM) ;; max 20% annual
    (var-set stability-fee-bps new-fee-bps)
    (ok true)
  )
)

(define-public (set-mint-fee (new-fee-bps uint))
  (begin
    (asserts! (is-eq tx-sender (var-get governor)) ERR-NOT-AUTHORIZED)
    (asserts! (<= new-fee-bps u500) ERR-INVALID-PARAM) ;; max 5%
    (var-set mint-fee-bps new-fee-bps)
    (ok true)
  )
)

(define-public (set-redeem-fee (new-fee-bps uint))
  (begin
    (asserts! (is-eq tx-sender (var-get governor)) ERR-NOT-AUTHORIZED)
    (asserts! (<= new-fee-bps u500) ERR-INVALID-PARAM) ;; max 5%
    (var-set redeem-fee-bps new-fee-bps)
    (ok true)
  )
)

(define-public (set-governance-threshold (new-threshold uint))
  (begin
    (asserts! (is-eq tx-sender (var-get governor)) ERR-NOT-AUTHORIZED)
    (asserts! (> new-threshold u0) ERR-INVALID-PARAM)
    (var-set governance-token-threshold new-threshold)
    (ok true)
  )
)

;; Pause or unpause the contract (governor only)
(define-public (set-paused (paused bool))
  (begin
    (asserts! (is-eq tx-sender (var-get governor)) ERR-NOT-AUTHORIZED)
    (var-set contract-paused paused)
    (ok true)
  )
)

;; Withdraw accumulated protocol fees (governor only)
(define-public (withdraw-fees (recipient principal) (amount uint))
  (let
    (
      (contract-balance (stx-get-balance (as-contract tx-sender)))
      (locked (var-get total-collateral-locked))
      ;; Only STX not backing vaults can be withdrawn
      (available (if (> contract-balance locked) (- contract-balance locked) u0))
    )
    (asserts! (is-eq tx-sender (var-get governor)) ERR-NOT-AUTHORIZED)
    (asserts! (> amount u0) ERR-INVALID-AMOUNT)
    (asserts! (<= amount available) ERR-INSUFFICIENT-BALANCE)
    (try! (as-contract (stx-transfer? amount tx-sender recipient)))
    (ok true)
  )
)

;; ============================================================
;; SIP-010 METADATA (read-only)
;; ============================================================

(define-read-only (get-name)
  (ok "CortexFi Neurotech Index")
)

(define-read-only (get-symbol)
  (ok "cNEURO")
)

(define-read-only (get-decimals)
  (ok u6)
)

(define-read-only (get-balance (account principal))
  (ok (ft-get-balance cNEURO account))
)

(define-read-only (get-total-supply)
  (ok (ft-get-supply cNEURO))
)

(define-read-only (get-token-uri)
  (ok (some u"https://cortexfi.io/token/cneuro.json"))
)
