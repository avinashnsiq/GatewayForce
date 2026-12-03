/**
 * PayForceDashboardController
 * ---------------------------
 * Read-only backend for the GatewayForce dashboard. Four methods, four wrappers, no writes.
 *
 *   getKpis()                  the eight headline figures for the last 30 days
 *   getRevenueTrend(days)      one zero-filled point per day, oldest first, capped at 90 days
 *   getMethodBreakdown()       value and volume share per payment method type
 *   getActivityFeed(limit)     the newest Payment / Refund / Webhook rows merged into one stream
 *
 * All four are `@AuraEnabled(cacheable=true)` (UNIVERSAL RULE 4): every one of them reads for a
 * view and none of them writes, so none of them may perform DML. That is also why nothing here
 * calls PayForceAuditLogger - an audit row is a DML insert and would make these methods illegal
 * to mark cacheable, and a dashboard read is not an auditable business event in any case.
 *
 * SHARING
 *   `with sharing`, per UNIVERSAL RULE 8. This class aggregates real money across every merchant
 *   in the org, so a user must only ever see figures built from records their sharing rules
 *   already let them read. Settlement_Batch__c, Refund__c and Chargeback__c are all
 *   ControlledByParent, so their visibility follows Merchant__c and Payment__c automatically.
 *
 * =====================================================================================
 * NAMESPACE TRAP - read this before touching any query in this class
 * =====================================================================================
 *   The org carries the `GatewayForce` namespace. `sObject.get('Field__c')`,
 *   `getPopulatedFieldsAsMap()` keys and `Schema.getGlobalDescribe()` keys all come back
 *   PREFIXED (`GatewayForce__Status__c`), so a lookup on the bare name silently returns null.
 *
 *   `AggregateResult` is the same object interface, so the same trap applies to it. An
 *   unaliased grouped column would have to be read as `ar.get('GatewayForce__Status__c')`,
 *   which is exactly the hardcoded bare/prefixed name the contract forbids.
 *
 *   THE RULE HERE: every single column of every aggregate query in this class carries an
 *   explicit alias, and every read goes through that alias. A SOQL alias is a literal token
 *   chosen by the query author - the platform never namespaces it - so `ar.get('payStatus')`
 *   is prefix-proof in a namespaced org and in an unmanaged one alike. If you add a column,
 *   alias it. Do not add an unaliased column and then reach for `get('Field__c')`.
 *
 *   Everywhere outside the aggregate queries this class uses direct, compile-checked field
 *   access (`p.Merchant__r.Name`, `r.Refund_Amount__c`), which the compiler resolves against
 *   the namespace for us.
 *
 * QUERY BUDGET
 *   getKpis            exactly 4 SOQL, and the contract caps it at 4. The eight figures are
 *                      produced by (1) one Payment__c aggregate grouped by Status__c,
 *                      (2) one Refund__c aggregate, (3) one Settlement_Batch__c aggregate and
 *                      (4) one Chargeback__c COUNT(). PayForceDashboardControllerTest asserts
 *                      the delta on Limits.getQueries() so a fifth query fails the build.
 *   getRevenueTrend    1 SOQL. The zero-fill is done in memory, not by querying per day.
 *   getMethodBreakdown 1 SOQL.
 *   getActivityFeed    3 SOQL, one per source object, each already limited server-side.
 *   No query, and no DML, sits inside a loop anywhere in this class (UNIVERSAL RULE 1).
 *
 * ERROR POSTURE  (UNIVERSAL RULE 5)
 *   Every method wraps its body in a try/catch and rethrows as an `AuraHandledException`
 *   carrying a fixed, user-safe sentence. The real exception goes to the debug log only, so a
 *   SOQL or governor failure never reaches the browser as a stack trace or a field name. The
 *   message is set twice - through the constructor and through `setMessage` - because
 *   `AuraHandledException.getMessage()` otherwise reports "Script-thrown exception" and the
 *   client sees nothing useful.
 *
 * DEFINITIONS the contract left to the implementer, fixed here and asserted by the test class
 *   window          the last 30 days, anchored on CreatedDate for Payment__c, Refund__c and
 *                   Chargeback__c. CreatedDate is the only timestamp on those objects that is
 *                   never null - Processed_Date__c is nullable on both Payment__c and Refund__c,
 *                   so anchoring on it would silently drop rows. Anchoring all three on the same
 *                   field also means the eight figures describe one single cohort of records.
 *                   Settlement_Batch__c is the documented exception: it is windowed on the
 *                   required Batch_Date__c, because a batch built today for last week's payout
 *                   belongs in last week's bucket, and being required the field is never null.
 *   VOLUME_STATUSES Captured, Refunded, Partially Refunded, Disputed - the Payment__c statuses
 *                   where the gateway actually took the money. Authorized is a hold, not
 *                   settled volume; Pending, Failed and Voided never moved any.
 *   SUCCESS_STATUSES  VOLUME_STATUSES plus Authorized - a payment that authorised or better did
 *                   not fail. successRate is that count over every payment created in the
 *                   window, as a percent to two decimal places.
 *   grossVolume     SUM(Amount__c) over VOLUME_STATUSES.
 *   netVolume       grossVolume minus SUM(Total_Refunded__c) over the same rows. That is
 *                   arithmetically identical to SUM(Net_Amount__c), since Net_Amount__c is the
 *                   formula Amount__c - Total_Refunded__c, but it is computed from the two
 *                   stored fields so the aggregate never has to sum a formula field.
 *   refundedAmount / refundCount
 *                   Refund__c rows at Status__c Processed - money that actually went back. That
 *                   is the same filter the Payment__c.Total_Refunded__c roll-up uses, so the two
 *                   halves of the dashboard agree.
 *   pendingSettlementAmount
 *                   SUM(Expected_Amount__c) of Settlement_Batch__c still at Reconciliation
 *                   Status Pending. Deposited_Amount__c is deliberately not used: what is
 *                   pending is what is still owed, not what has already landed.
 *   disputeCount    Chargeback__c rows filed in the window. Chargeback__c is the dispute object;
 *                   Payment__c.Status__c = Disputed is the payment-side mirror of the same fact
 *                   and counting both would double count.
 *   method breakdown / activity feed
 *                   NOT windowed. The contract scopes only getKpis to 30 days, and a method mix
 *                   or an activity stream truncated at 30 days would be a different feature.
 *
 * FIELD PROVENANCE
 *   Every API name and every picklist value below was read out of
 *   objects/Payment__c/fields/, objects/Refund__c/fields/, objects/Settlement_Batch__c/fields/,
 *   objects/Chargeback__c/fields/ and objects/Webhook_Event__c/fields/. Nothing is guessed.
 *   Total_Refunded__c is a roll-up summary and Net_Amount__c is a formula - both are read-only,
 *   and neither is written anywhere in this class.
 *
 * SECURITY
 *   No card number, CVV, expiry or gateway secret is read, derived or returned. The only
 *   instrument detail that reaches the client is the Payment_Method_Type__c picklist label
 *   ("Credit Card", "PayPal"), which identifies a rail and not an instrument. The activity feed
 *   deliberately does not surface Gateway_Transaction_Token__c: the dashboard is a summary
 *   surface and an opaque gateway token has no business being rendered on one.
 */
public with sharing class PayForceDashboardController {
    // ==================================================================================
    // WRAPPERS
    // Every member is `@AuraEnabled public` per UNIVERSAL RULE 6.
    // ==================================================================================

    /** The eight headline figures. Every member is non-null: money is 0.00, counts are 0. */
    public class Kpis {
        /** Money captured in the window, before refunds. */
        @AuraEnabled
        public Decimal grossVolume;

        /** grossVolume less everything refunded off those same payments. */
        @AuraEnabled
        public Decimal netVolume;

        /** Every Payment__c created in the window, whatever its status. */
        @AuraEnabled
        public Integer transactionCount;

        /** Percent, 0.00 to 100.00, two decimal places. 0.00 when there were no transactions. */
        @AuraEnabled
        public Decimal successRate;

        /** Sum of Refund__c.Refund_Amount__c at status Processed. */
        @AuraEnabled
        public Decimal refundedAmount;

        /** Number of those Processed refunds. */
        @AuraEnabled
        public Integer refundCount;

        /** Expected payout still sitting at Reconciliation_Status__c Pending. */
        @AuraEnabled
        public Decimal pendingSettlementAmount;

        /** Chargeback__c rows filed in the window. */
        @AuraEnabled
        public Integer disputeCount;

        /** Starts at a fully populated zero so the LWC never has to null-check a figure. */
        public Kpis() {
            this.grossVolume = ZERO_MONEY;
            this.netVolume = ZERO_MONEY;
            this.transactionCount = 0;
            this.successRate = ZERO_PERCENT;
            this.refundedAmount = ZERO_MONEY;
            this.refundCount = 0;
            this.pendingSettlementAmount = ZERO_MONEY;
            this.disputeCount = 0;
        }
    }

    /** One day of the revenue trend. Always present even when nothing happened that day. */
    public class TrendPoint {
        /** Short axis label, e.g. "24 Aug". Built in GMT so it can never name the wrong day. */
        @AuraEnabled
        public String dayLabel;

        /** The day itself. Serialises to the LWC as an ISO "yyyy-mm-dd" string. */
        @AuraEnabled
        public Date isoDate;

        /** Captured volume for that day. 0.00 on a day with no payments. */
        @AuraEnabled
        public Decimal amount;

        public TrendPoint(Date day, Decimal amount) {
            this.isoDate = day;
            this.dayLabel = labelForDay(day);
            this.amount = money(amount);
        }
    }

    /** One payment method type's slice of the captured-and-authorised book. */
    public class MethodShare implements Comparable {
        /** Payment__c.Payment_Method_Type__c, or "Unspecified" for rows that carry none. */
        @AuraEnabled
        public String methodType;

        @AuraEnabled
        public Decimal amount;

        @AuraEnabled
        public Integer transactionCount;

        /** Share of total value, not of count. Percent to two decimal places. */
        @AuraEnabled
        public Decimal sharePercent;

        public MethodShare(String methodType, Decimal amount, Integer transactionCount) {
            this.methodType = methodType;
            this.amount = money(amount);
            this.transactionCount = (transactionCount == null) ? 0 : transactionCount;
            this.sharePercent = ZERO_PERCENT;
        }

        /**
         * Largest slice first, ties broken alphabetically so the order is deterministic.
         * List.sort() is not documented as stable, so the tie-break is not decoration - without
         * it two equal-value methods could swap places between calls and the chart legend would
         * jitter.
         */
        public Integer compareTo(Object other) {
            MethodShare that = (MethodShare) other;
            Decimal mine = (this.amount == null) ? ZERO_MONEY : this.amount;
            Decimal theirs = (that.amount == null) ? ZERO_MONEY : that.amount;
            if (mine > theirs) {
                return -1;
            }
            if (mine < theirs) {
                return 1;
            }
            String mineLabel = (this.methodType == null) ? '' : this.methodType;
            String theirLabel = (that.methodType == null) ? '' : that.methodType;
            return mineLabel.compareTo(theirLabel);
        }
    }

    /** One row of the merged activity stream. */
    public class ActivityItem implements Comparable {
        /**
         * Stable iterator key for the LWC, "<source>-<recordId>". Distinct from recordId on
         * purpose: recordId is what you navigate to, id is what you key a for:each on, and
         * keeping them separate means a future source that surfaces the same record twice
         * cannot collide.
         */
        @AuraEnabled
        public String id;

        /** One of: payment, refund, webhook, settlement, dispute. Never null. */
        @AuraEnabled
        public String iconKey;

        @AuraEnabled
        public String title;

        @AuraEnabled
        public String subtitle;

        /** CreatedDate of the source row - see the header for why not Processed_Date__c. */
        @AuraEnabled
        public DateTime occurredAt;

        /** The record to navigate to. */
        @AuraEnabled
        public Id recordId;

        /** Newest first. Nulls last, then the feed key, so the order is fully deterministic. */
        public Integer compareTo(Object other) {
            ActivityItem that = (ActivityItem) other;
            if (this.occurredAt != null && that.occurredAt != null) {
                if (this.occurredAt > that.occurredAt) {
                    return -1;
                }
                if (this.occurredAt < that.occurredAt) {
                    return 1;
                }
            } else if (this.occurredAt == null && that.occurredAt != null) {
                return 1;
            } else if (this.occurredAt != null && that.occurredAt == null) {
                return -1;
            }
            String mineKey = (this.id == null) ? '' : this.id;
            String theirKey = (that.id == null) ? '' : that.id;
            return mineKey.compareTo(theirKey);
        }
    }

    // ==================================================================================
    // CONSTANTS
    // ==================================================================================

    private static final Decimal ZERO_MONEY = 0.00;
    private static final Decimal ZERO_PERCENT = 0.00;
    private static final Integer MONEY_SCALE = 2;
    private static final Integer PERCENT_SCALE = 2;

    /** Intermediate scale for the percent division, so the rounding happens once, at the end. */
    private static final Integer PERCENT_WORKING_SCALE = 8;

    /** Typed Decimal rather than a bare 100 literal, so multiply() has nothing to widen. */
    private static final Decimal PERCENT_MULTIPLIER = 100.00;

    /** Contract: getKpis is scoped to the last 30 days. */
    @TestVisible
    private static final Integer KPI_WINDOW_DAYS = 30;

    /** Contract: "Cap days at 90." */
    @TestVisible
    private static final Integer TREND_MAX_DAYS = 90;

    /** Used when the caller passes null or a non-positive day count. */
    @TestVisible
    private static final Integer TREND_DEFAULT_DAYS = 30;

    /** Contract: the activity feed is "capped at 50". */
    @TestVisible
    private static final Integer ACTIVITY_MAX_ITEMS = 50;

    /** Used when the caller passes null or a non-positive limit. */
    @TestVisible
    private static final Integer ACTIVITY_DEFAULT_ITEMS = 20;

    // Payment__c.Status__c - objects/Payment__c/fields/Status__c.field-meta.xml (restricted).
    private static final String PAYMENT_STATUS_AUTHORIZED = 'Authorized';
    private static final String PAYMENT_STATUS_CAPTURED = 'Captured';
    private static final String PAYMENT_STATUS_REFUNDED = 'Refunded';
    private static final String PAYMENT_STATUS_PARTIALLY_REFUNDED = 'Partially Refunded';
    private static final String PAYMENT_STATUS_DISPUTED = 'Disputed';

    /** Statuses where the money actually moved. Feeds grossVolume, netVolume and the trend. */
    @TestVisible
    private static final Set<String> VOLUME_STATUSES = new Set<String>{
        PAYMENT_STATUS_CAPTURED,
        PAYMENT_STATUS_REFUNDED,
        PAYMENT_STATUS_PARTIALLY_REFUNDED,
        PAYMENT_STATUS_DISPUTED
    };

    /** Statuses that count as "did not fail". Numerator of successRate. */
    @TestVisible
    private static final Set<String> SUCCESS_STATUSES = new Set<String>{
        PAYMENT_STATUS_AUTHORIZED,
        PAYMENT_STATUS_CAPTURED,
        PAYMENT_STATUS_REFUNDED,
        PAYMENT_STATUS_PARTIALLY_REFUNDED,
        PAYMENT_STATUS_DISPUTED
    };

    /** Contract: the method breakdown covers "Captured and Authorized payments". */
    @TestVisible
    private static final Set<String> BREAKDOWN_STATUSES = new Set<String>{
        PAYMENT_STATUS_CAPTURED,
        PAYMENT_STATUS_AUTHORIZED
    };

    /** Refund__c.Status__c - objects/Refund__c/fields/Status__c.field-meta.xml (restricted). */
    private static final String REFUND_STATUS_PROCESSED = 'Processed';

    /** Settlement_Batch__c.Reconciliation_Status__c - deployed values Pending/Reconciled/Mismatch. */
    private static final String RECONCILIATION_STATUS_PENDING = 'Pending';

    /** Webhook_Event__c.Event_Type__c - deployed, restricted values used for icon routing. */
    private static final String WEBHOOK_EVENT_PAYOUT_SETTLED = 'payout.settled';
    private static final String WEBHOOK_EVENT_CHARGEBACK_CREATED = 'chargeback.created';
    private static final String WEBHOOK_EVENT_OTHER = 'Other';

    // Contract: iconKey is one of exactly these five.
    private static final String ICON_PAYMENT = 'payment';
    private static final String ICON_REFUND = 'refund';
    private static final String ICON_WEBHOOK = 'webhook';
    private static final String ICON_SETTLEMENT = 'settlement';
    private static final String ICON_DISPUTE = 'dispute';

    /** The complete legal icon set. The test asserts every emitted key is a member. */
    @TestVisible
    private static final Set<String> ALLOWED_ICON_KEYS = new Set<String>{
        ICON_PAYMENT,
        ICON_REFUND,
        ICON_WEBHOOK,
        ICON_SETTLEMENT,
        ICON_DISPUTE
    };

    /** Feed key prefixes. Separate from the icon keys, which vary by status and event type. */
    private static final String FEED_PREFIX_PAYMENT = 'payment-';
    private static final String FEED_PREFIX_REFUND = 'refund-';
    private static final String FEED_PREFIX_WEBHOOK = 'webhook-';

    /** Shown when Payment_Method_Type__c is blank - the field is optional on the object. */
    @TestVisible
    private static final String UNSPECIFIED_METHOD = 'Unspecified';

    private static final String SUBTITLE_SEPARATOR = ' - ';

    // User-facing failure messages. Fixed wording, no record data, no exception text.
    @TestVisible
    private static final String KPI_ERROR = 'The dashboard could not load its key figures. Please try again.';
    @TestVisible
    private static final String TREND_ERROR = 'The dashboard could not load the revenue trend. Please try again.';
    @TestVisible
    private static final String BREAKDOWN_ERROR = 'The dashboard could not load the payment method breakdown. Please try again.';
    @TestVisible
    private static final String FEED_ERROR = 'The dashboard could not load recent activity. Please try again.';

    // ==================================================================================
    // getKpis
    // ==================================================================================

    /**
     * The eight headline figures for the last 30 days.
     *
     * Exactly four SOQL queries, which is the contract's hard ceiling. Every aggregate column is
     * aliased - see the NAMESPACE TRAP note in the class header before adding another.
     *
     * @return a fully populated Kpis. Never null, and no member is ever null.
     */
    @AuraEnabled(cacheable=true)
    public static Kpis getKpis() {
        try {
            DateTime windowStart = System.now().addDays(-KPI_WINDOW_DAYS);
            Date windowStartDate = Date.today().addDays(-KPI_WINDOW_DAYS);

            Kpis figures = new Kpis();

            // ---------------------------------------------------------------- QUERY 1 of 4
            // One pass over Payment__c grouped by status yields four of the eight figures:
            // transactionCount, successRate, grossVolume and netVolume. Summing the stored
            // Total_Refunded__c roll-up alongside Amount__c is what lets netVolume come out of
            // this same query instead of costing a fifth.
            Integer totalPayments = 0;
            Integer successfulPayments = 0;
            Decimal grossVolume = 0;
            Decimal refundedOffVolume = 0;

            for (AggregateResult row : [
                SELECT
                    Status__c payStatus,
                    COUNT(Id) payCount,
                    SUM(Amount__c) payAmount,
                    SUM(Total_Refunded__c) payRefunded
                FROM Payment__c
                WHERE CreatedDate >= :windowStart
                WITH USER_MODE
                GROUP BY Status__c
            ]) {
                String statusValue = (String) row.get('payStatus');
                Integer rowsInGroup = toInteger(row.get('payCount'));

                totalPayments += rowsInGroup;
                if (SUCCESS_STATUSES.contains(statusValue)) {
                    successfulPayments += rowsInGroup;
                }
                if (VOLUME_STATUSES.contains(statusValue)) {
                    grossVolume += toDecimal(row.get('payAmount'));
                    refundedOffVolume += toDecimal(row.get('payRefunded'));
                }
            }

            figures.transactionCount = totalPayments;
            figures.grossVolume = money(grossVolume);
            figures.netVolume = money(grossVolume - refundedOffVolume);
            // Widened by assignment rather than by Decimal.valueOf(): assignment conversion from
            // Integer to Decimal is unambiguous, whereas valueOf() has both a Long and a Double
            // overload for the compiler to choose between.
            Decimal successNumerator = successfulPayments;
            Decimal successDenominator = totalPayments;
            figures.successRate = percentage(successNumerator, successDenominator);

            // ---------------------------------------------------------------- QUERY 2 of 4
            // Processed refunds only - the same filter Payment__c.Total_Refunded__c rolls up.
            // An aggregate with no GROUP BY always returns exactly one row, but it is read
            // through a list so that a zero-row result could never throw a QueryException.
            List<AggregateResult> refundRows = [
                SELECT COUNT(Id) refundRowCount, SUM(Refund_Amount__c) refundTotal
                FROM Refund__c
                WHERE Status__c = :REFUND_STATUS_PROCESSED AND CreatedDate >= :windowStart
                WITH USER_MODE
            ];
            if (!refundRows.isEmpty()) {
                figures.refundCount = toInteger(refundRows[0].get('refundRowCount'));
                figures.refundedAmount = money(toDecimal(refundRows[0].get('refundTotal')));
            }

            // ---------------------------------------------------------------- QUERY 3 of 4
            // Windowed on Batch_Date__c, not CreatedDate - see the header. Batch_Date__c is a
            // required Date field, so this comparison takes a Date, not a DateTime.
            List<AggregateResult> settlementRows = [
                SELECT SUM(Expected_Amount__c) pendingTotal
                FROM Settlement_Batch__c
                WHERE Reconciliation_Status__c = :RECONCILIATION_STATUS_PENDING AND Batch_Date__c >= :windowStartDate
                WITH USER_MODE
            ];
            if (!settlementRows.isEmpty()) {
                figures.pendingSettlementAmount = money(toDecimal(settlementRows[0].get('pendingTotal')));
            }

            // ---------------------------------------------------------------- QUERY 4 of 4
            // Chargeback__c carries no amount field of its own, so a count is all there is to
            // take here; the disputed value lives on the parent Payment__c.Amount__c.
            figures.disputeCount = [SELECT COUNT() FROM Chargeback__c WHERE CreatedDate >= :windowStart WITH USER_MODE];

            return figures;
        } catch (Exception e) {
            System.debug(LoggingLevel.ERROR, 'PayForceDashboardController.getKpis failed - ' + e.getTypeName() + ': ' + e.getMessage());
            throw uiError(KPI_ERROR);
        }
    }

    // ==================================================================================
    // getRevenueTrend
    // ==================================================================================

    /**
     * Captured volume per day, one entry per day with no gaps, oldest first.
     *
     * The zero-fill is the point of this method: a chart that silently omits a quiet day draws a
     * straight line across it and lies about the shape of the week. One aggregate query buckets
     * whatever exists, then the full day range is walked in memory and any day the query did not
     * return is emitted as 0.00.
     *
     * Day bucketing uses DAY_ONLY(convertTimezone(CreatedDate)) so the boundaries are the running
     * user's local midnights, which is also the frame Date.today() works in - the two agree, so
     * "today" is always the last point.
     *
     * @param days how many days to cover, including today. Null or below 1 becomes 30; anything
     *             above 90 is capped at 90, per the contract.
     * @return exactly `days` points, oldest first. Never null.
     */
    @AuraEnabled(cacheable=true)
    public static List<TrendPoint> getRevenueTrend(Integer days) {
        try {
            Integer span = clampToRange(days, 1, TREND_MAX_DAYS, TREND_DEFAULT_DAYS);

            Date firstDay = Date.today().addDays(-(span - 1));
            // Local midnight at the start of the first day, so the whole of that day is in scope.
            DateTime windowStart = DateTime.newInstance(firstDay, Time.newInstance(0, 0, 0, 0));

            Map<Date, Decimal> amountByDay = new Map<Date, Decimal>();
            for (AggregateResult row : [
                SELECT DAY_ONLY(convertTimezone(CreatedDate)) trendDay, SUM(Amount__c) trendAmount
                FROM Payment__c
                WHERE CreatedDate >= :windowStart AND Status__c IN :VOLUME_STATUSES
                WITH USER_MODE
                GROUP BY DAY_ONLY(convertTimezone(CreatedDate))
            ]) {
                Date bucket = (Date) row.get('trendDay');
                if (bucket == null) {
                    continue;
                }
                // Map.get returns null for a key that is not present, which is the same thing as
                // "nothing counted for this day yet". Written out rather than as a numeric ternary
                // so the two branches cannot disagree on type.
                Decimal runningTotal = amountByDay.get(bucket);
                if (runningTotal == null) {
                    runningTotal = ZERO_MONEY;
                }
                amountByDay.put(bucket, runningTotal + toDecimal(row.get('trendAmount')));
            }

            List<TrendPoint> points = new List<TrendPoint>();
            for (Integer offset = 0; offset < span; offset++) {
                Date day = firstDay.addDays(offset);
                points.add(new TrendPoint(day, amountByDay.containsKey(day) ? amountByDay.get(day) : ZERO_MONEY));
            }
            return points;
        } catch (Exception e) {
            System.debug(
                LoggingLevel.ERROR,
                'PayForceDashboardController.getRevenueTrend failed - ' + e.getTypeName() + ': ' + e.getMessage()
            );
            throw uiError(TREND_ERROR);
        }
    }

    // ==================================================================================
    // getMethodBreakdown
    // ==================================================================================

    /**
     * Value and volume per Payment__c.Payment_Method_Type__c across Captured and Authorized
     * payments, largest slice first.
     *
     * sharePercent is share of VALUE, not of count, because that is the question a merchant is
     * actually asking of this chart. The shares therefore sum to 100.00 give or take the rounding
     * of the last slice; the test asserts that tolerance rather than an exact 100.
     *
     * Payment_Method_Type__c is optional on the object, so the null group is real and is labelled
     * "Unspecified" rather than dropped - dropping it would make the shares sum to less than 100
     * with no visible explanation.
     *
     * @return one MethodShare per method type present. Empty list when there is nothing to show.
     */
    @AuraEnabled(cacheable=true)
    public static List<MethodShare> getMethodBreakdown() {
        try {
            List<MethodShare> shares = new List<MethodShare>();
            Decimal totalAmount = 0;

            for (AggregateResult row : [
                SELECT Payment_Method_Type__c methodKey, COUNT(Id) methodCount, SUM(Amount__c) methodAmount
                FROM Payment__c
                WHERE Status__c IN :BREAKDOWN_STATUSES
                WITH USER_MODE
                GROUP BY Payment_Method_Type__c
            ]) {
                String methodType = (String) row.get('methodKey');
                Decimal amount = toDecimal(row.get('methodAmount'));
                totalAmount += amount;

                shares.add(
                    new MethodShare(
                        String.isBlank(methodType) ? UNSPECIFIED_METHOD : methodType,
                        amount,
                        toInteger(row.get('methodCount'))
                    )
                );
            }

            // Second pass, not a second query: the denominator is only known once every group
            // has been read.
            for (MethodShare share : shares) {
                share.sharePercent = percentage(share.amount, totalAmount);
            }

            shares.sort();
            return shares;
        } catch (Exception e) {
            System.debug(
                LoggingLevel.ERROR,
                'PayForceDashboardController.getMethodBreakdown failed - ' + e.getTypeName() + ': ' + e.getMessage()
            );
            throw uiError(BREAKDOWN_ERROR);
        }
    }

    // ==================================================================================
    // getActivityFeed
    // ==================================================================================

    /**
     * The newest Payment__c, Refund__c and Webhook_Event__c rows, merged into one stream,
     * newest first.
     *
     * Three queries, each already limited server-side to the requested size, then merged and
     * trimmed in memory. Taking N from each source and keeping the best N of the 3N is what
     * makes the merge correct: taking N/3 from each would starve a source that happens to be
     * quiet and pad the feed with stale rows from the others.
     *
     * occurredAt is CreatedDate on all three sources, and each query orders on CreatedDate too.
     * That is deliberate: Payment__c.Processed_Date__c, Refund__c.Processed_Date__c and
     * Webhook_Event__c.Received_Date__c are all nullable, so ordering on them would need
     * per-source null handling AND would make the server-side LIMIT select a different N than
     * the one the in-memory sort then ranks - the merge would quietly stop being the true top N.
     * CreatedDate is never null and is exactly what "the most recent rows" means.
     *
     * @param limitSize how many items to return. Null or below 1 becomes 20; anything above 50
     *                  is capped at 50, per the contract.
     * @return at most `limitSize` items, newest first. Never null.
     */
    @AuraEnabled(cacheable=true)
    public static List<ActivityItem> getActivityFeed(Integer limitSize) {
        try {
            Integer feedLimit = clampToRange(limitSize, 1, ACTIVITY_MAX_ITEMS, ACTIVITY_DEFAULT_ITEMS);
            List<ActivityItem> items = new List<ActivityItem>();

            // Merchant__c is selected as well as Merchant__r.Name. Traversing a relationship does
            // not reliably populate the lookup field itself, and reading an unqueried field is an
            // SObjectException at runtime - the subtitle builder tests that Id before it trusts
            // the relationship.
            for (Payment__c payment : [
                SELECT Id, Name, Status__c, Amount__c, Currency__c, CreatedDate, Merchant__c, Merchant__r.Name
                FROM Payment__c
                WITH USER_MODE
                ORDER BY CreatedDate DESC, Name DESC
                LIMIT :feedLimit
            ]) {
                items.add(toActivity(payment));
            }

            for (Refund__c refundRecord : [
                SELECT Id, Name, Status__c, Refund_Amount__c, CreatedDate, Payment__r.Name, Payment__r.Currency__c
                FROM Refund__c
                WITH USER_MODE
                ORDER BY CreatedDate DESC, Name DESC
                LIMIT :feedLimit
            ]) {
                items.add(toActivity(refundRecord));
            }

            for (Webhook_Event__c webhookEvent : [
                SELECT Id, Name, Event_Type__c, Processing_Status__c, CreatedDate
                FROM Webhook_Event__c
                WITH USER_MODE
                ORDER BY CreatedDate DESC, Name DESC
                LIMIT :feedLimit
            ]) {
                items.add(toActivity(webhookEvent));
            }

            items.sort();

            if (items.size() <= feedLimit) {
                return items;
            }
            List<ActivityItem> trimmed = new List<ActivityItem>();
            for (Integer i = 0; i < feedLimit; i++) {
                trimmed.add(items[i]);
            }
            return trimmed;
        } catch (Exception e) {
            System.debug(
                LoggingLevel.ERROR,
                'PayForceDashboardController.getActivityFeed failed - ' + e.getTypeName() + ': ' + e.getMessage()
            );
            throw uiError(FEED_ERROR);
        }
    }

    // ==================================================================================
    // ACTIVITY ITEM BUILDERS
    // Direct field access throughout - no get('Field__c'), which would need the namespace.
    // ==================================================================================

    /** A payment becomes a "dispute" row once its status says a chargeback landed on it. */
    private static ActivityItem toActivity(Payment__c payment) {
        ActivityItem item = new ActivityItem();
        item.recordId = payment.Id;
        item.id = FEED_PREFIX_PAYMENT + payment.Id;
        item.iconKey = (payment.Status__c == PAYMENT_STATUS_DISPUTED) ? ICON_DISPUTE : ICON_PAYMENT;
        item.title = 'Payment ' + payment.Name;
        item.occurredAt = payment.CreatedDate;

        List<String> parts = new List<String>();
        if (String.isNotBlank(payment.Status__c)) {
            parts.add(payment.Status__c);
        }
        parts.add(formatMoney(payment.Currency__c, payment.Amount__c));
        // Merchant__c is a nullable Lookup, so Merchant__r can legitimately be null even though
        // it was selected. Guard rather than assume.
        if (payment.Merchant__c != null && payment.Merchant__r != null && String.isNotBlank(payment.Merchant__r.Name)) {
            parts.add(payment.Merchant__r.Name);
        }
        item.subtitle = String.join(parts, SUBTITLE_SEPARATOR);
        return item;
    }

    /**
     * Refund__c carries no currency of its own, so the parent payment's Currency__c is used.
     * Payment__c is Master-Detail on Refund__c, so the parent is always there.
     */
    private static ActivityItem toActivity(Refund__c refundRecord) {
        ActivityItem item = new ActivityItem();
        item.recordId = refundRecord.Id;
        item.id = FEED_PREFIX_REFUND + refundRecord.Id;
        item.iconKey = ICON_REFUND;
        item.title = 'Refund ' + refundRecord.Name;
        item.occurredAt = refundRecord.CreatedDate;

        String currencyCode = (refundRecord.Payment__r == null) ? null : refundRecord.Payment__r.Currency__c;
        String paymentName = (refundRecord.Payment__r == null) ? null : refundRecord.Payment__r.Name;

        List<String> parts = new List<String>();
        if (String.isNotBlank(refundRecord.Status__c)) {
            parts.add(refundRecord.Status__c);
        }
        parts.add(formatMoney(currencyCode, refundRecord.Refund_Amount__c));
        if (String.isNotBlank(paymentName)) {
            parts.add('on ' + paymentName);
        }
        item.subtitle = String.join(parts, SUBTITLE_SEPARATOR);
        return item;
    }

    /** Two webhook event types earn their own icon; everything else is a plain webhook. */
    private static ActivityItem toActivity(Webhook_Event__c webhookEvent) {
        String eventType = String.isBlank(webhookEvent.Event_Type__c) ? WEBHOOK_EVENT_OTHER : webhookEvent.Event_Type__c;

        ActivityItem item = new ActivityItem();
        item.recordId = webhookEvent.Id;
        item.id = FEED_PREFIX_WEBHOOK + webhookEvent.Id;
        item.iconKey = iconForWebhookEvent(eventType);
        item.title = 'Webhook ' + webhookEvent.Name;
        item.occurredAt = webhookEvent.CreatedDate;

        List<String> parts = new List<String>{ eventType };
        if (String.isNotBlank(webhookEvent.Processing_Status__c)) {
            parts.add(webhookEvent.Processing_Status__c);
        }
        item.subtitle = String.join(parts, SUBTITLE_SEPARATOR);
        return item;
    }

    /** Routes a deployed Webhook_Event__c.Event_Type__c value onto one of the five icon keys. */
    @TestVisible
    private static String iconForWebhookEvent(String eventType) {
        if (WEBHOOK_EVENT_PAYOUT_SETTLED.equals(eventType)) {
            return ICON_SETTLEMENT;
        }
        if (WEBHOOK_EVENT_CHARGEBACK_CREATED.equals(eventType)) {
            return ICON_DISPUTE;
        }
        return ICON_WEBHOOK;
    }

    // ==================================================================================
    // SMALL HELPERS
    // ==================================================================================

    /**
     * Clamps a client-supplied size onto a legal range.
     * Null, or anything below `minimum`, falls back to `fallback` rather than to `minimum`: a
     * caller that sent 0 or a negative almost certainly meant "you decide", and answering with a
     * one-day chart or a one-row feed would be a worse guess than the documented default.
     */
    @TestVisible
    private static Integer clampToRange(Integer supplied, Integer minimum, Integer maximum, Integer fallback) {
        if (supplied == null || supplied < minimum) {
            return fallback;
        }
        return (supplied > maximum) ? maximum : supplied;
    }

    /** Null-safe currency normalisation. Every money figure leaves this class at two decimals. */
    private static Decimal money(Decimal value) {
        return ((value == null) ? ZERO_MONEY : value).setScale(MONEY_SCALE, System.RoundingMode.HALF_UP);
    }

    /**
     * part/whole as a percent to two decimal places. A zero, negative or null denominator gives
     * 0.00 rather than throwing - an empty dashboard is a legitimate state, not an error. The
     * division carries eight working decimals so the single rounding happens at the end.
     */
    private static Decimal percentage(Decimal part, Decimal whole) {
        if (part == null || whole == null || whole <= 0) {
            return ZERO_PERCENT;
        }
        return (part.divide(whole, PERCENT_WORKING_SCALE, System.RoundingMode.HALF_UP) * PERCENT_MULTIPLIER)
            .setScale(PERCENT_SCALE, System.RoundingMode.HALF_UP);
    }

    /**
     * Short axis label for a day, e.g. "24 Aug".
     * Built with newInstanceGmt/formatGmt rather than the local-timezone pair: a Date has no time
     * of day, and formatting it through the user's timezone can slide the rendered label onto the
     * neighbouring day. Noon GMT is far enough from either midnight that no offset can move it.
     */
    private static String labelForDay(Date day) {
        if (day == null) {
            return '';
        }
        return DateTime.newInstanceGmt(day, Time.newInstance(12, 0, 0, 0)).formatGmt('dd MMM');
    }

    /** Formats "USD 120.00", or just "120.00" when the payment carries no currency. */
    private static String formatMoney(String currencyCode, Decimal amount) {
        String prefix = String.isBlank(currencyCode) ? '' : currencyCode.trim() + ' ';
        return prefix + String.valueOf(money(amount));
    }

    /** SUM() returns null for an empty group; every caller wants 0 instead. */
    private static Decimal toDecimal(Object aggregateValue) {
        if (aggregateValue == null) {
            return ZERO_MONEY;
        }
        return (Decimal) aggregateValue;
    }

    /** COUNT() is an Integer, but stays null-safe for symmetry with toDecimal. */
    private static Integer toInteger(Object aggregateValue) {
        if (aggregateValue == null) {
            return 0;
        }
        return (Integer) aggregateValue;
    }

    /**
     * Builds the exception the client is allowed to see.
     * setMessage is called as well as the constructor because AuraHandledException.getMessage()
     * otherwise reports "Script-thrown exception", which tells neither the user nor the test
     * anything. Nothing derived from the caught exception is ever passed in here.
     */
    private static AuraHandledException uiError(String userMessage) {
        AuraHandledException error = new AuraHandledException(userMessage);
        error.setMessage(userMessage);
        return error;
    }
}