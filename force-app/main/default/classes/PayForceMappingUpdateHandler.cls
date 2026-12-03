/**
 * PayForceMappingUpdateHandler
 * =============================
 * For a payment that just became Captured, finds the record it was raised against
 * (Payment__c.Related_Record_Id__c), finds the enabled Payment_Object_Mapping__c for that record's
 * object type, and reduces the mapped amount field by what was just paid. When that same payment is
 * later refunded, the reverse happens - the mapped field is increased back by whatever new amount
 * Total_Refunded__c gained since the last time this ran.
 *
 * REUSES THE READ SIDE OF Payment_Object_Mapping__c, ADDS THE WRITE SIDE
 *   PayForceObjectMappingService/PayForceLinkService only ever read a mapped field, to suggest a
 *   starting amount when a link is raised. Nothing before this class ever wrote back to it - this is
 *   that missing other half, kept separate rather than folded into PayForceObjectMappingService
 *   because that class is the mapping admin's CRUD surface, not a payment-completion handler.
 *
 * THREE ENTRY POINTS, ONE CORE, FOR THE CAPTURE SIDE
 *   applyNow runs synchronously, inline in PayForceCapturedPaymentTriggerHandler's own trigger
 *   transaction, immediately after a capture - the common case, since plain DML in Apex is not
 *   FLS/CRUD-checked. It fails for a Guest User or a Community licence, though: both have Payment_
 *   Object_Mapping__c itself walled off from their licence type entirely (the same "No such relation"/
 *   "not supported" wall PayForceMyPaymentsController hits on Account - see that class's own header),
 *   so reading the mapping throws regardless of DML mode. handle is the PayForce_Mapping_Update__e
 *   subscriber PayForceCapturedPaymentTriggerHandler falls back to when applyNow throws, running as
 *   the Automated Process user instead - but delivery of a platform event published from inside a
 *   trigger proved unreliable in practice in this org, for reasons that resisted every diagnostic this
 *   session tried (the identical logic is provably correct: it passes end to end through genuine
 *   EventBus.publish and delivery in a test, and directly, simulated as the Automated Process user
 *   via System.runAs - yet real production delivery for THIS event, published from a trigger, did not
 *   arrive across three separate live tests). PayForceMappingUpdateSweepScheduler is the guaranteed
 *   backstop: a small scheduled batch, running as whichever admin scheduled it - never Guest, never
 *   Community - that sweeps up anything still unmarked. Mapping_Applied__c is what makes calling this
 *   more than once safe: whichever path gets there first wins, and nothing decrements twice.
 *
 * REFUNDS DO NOT NEED THE SAME EVENT FALLBACK
 *   Every refund in this app is raised by staff through PayForceRefundController/
 *   PayForceTransactionController - never by a Guest or Community payer - so applyRefundsNow's
 *   synchronous attempt is the normal case here, not the exception. The sweep batch is still the
 *   backstop if it ever throws for some other reason.
 *
 * WHY Mapping_Refund_Applied__c AND NOT JUST "HAS THIS PAYMENT BEEN REFUNDED" (A BOOLEAN)
 *   A payment can be partially refunded more than once. Recording the running total already applied,
 *   not a one-shot flag, is what lets a second, later, larger refund add back only the new difference
 *   rather than the whole amount again.
 *
 * WHY GROUPED BY SObjectType RATHER THAN ONE QUERY PER PAYMENT
 *   Related_Record_Id__c is deliberately a plain Id, not a lookup (see PayForceLinkService's own
 *   comment on that field), so a batch of payments can point at several different object types.
 *   Grouping first means at most one dynamic SOQL and one dynamic update per object type actually
 *   involved, never per record.
 *
 * WHY THE DECREMENT IS FLOORED AT ZERO
 *   The mapped field is what is still owed, and several links raised against one record for more
 *   than it started at - the ordinary result of repeated testing, or simply overpayment - must not
 *   read as the record now being owed money in the other direction. A floored decrement means a
 *   full refund of the payment that crossed zero adds back more than that payment actually took off
 *   (it adds back its whole nominal amount, since nothing here records how much of it was actually
 *   applied before hitting the floor) - accepted as a rare edge case of an already-unusual state
 *   (overpayment followed by a full refund), not one worth tracking a second running figure for.
 */
public without sharing class PayForceMappingUpdateHandler {
    private static final String STATUS_CAPTURED = 'Captured';

    /** Only these can sensibly hold a running money balance - a Percent field cannot. */
    private static final Set<Schema.DisplayType> DECREMENTABLE_TYPES = new Set<Schema.DisplayType>{
        Schema.DisplayType.CURRENCY, Schema.DisplayType.DOUBLE, Schema.DisplayType.INTEGER, Schema.DisplayType.LONG
    };

    // ------------------------------------------------------------------ capture side

    /**
     * The PayForce_Mapping_Update__e subscriber - best effort, since nobody is left to hand a
     * failure to at this point. Errors are logged, never thrown.
     */
    public static void handle(List<PayForce_Mapping_Update__e> events) {
        Set<Id> paymentIds = new Set<Id>();
        for (PayForce_Mapping_Update__e evt : events) {
            Id paymentId = safeId(evt.Payment_Id__c);
            if (paymentId != null) {
                paymentIds.add(paymentId);
            }
        }
        try {
            applyCaptures(paymentIds);
        } catch (Exception e) {
            System.debug(LoggingLevel.ERROR,
                'PayForceMappingUpdateHandler could not process ' + paymentIds + ': ' +
                    e.getTypeName() + ': ' + e.getMessage());
        }
    }

    /**
     * Runs the same work synchronously, inline in the caller's own transaction. Exceptions are not
     * caught here - PayForceCapturedPaymentTriggerHandler needs to see a failure so it can fall back
     * to publishing PayForce_Mapping_Update__e for that payment instead. Also the entry point
     * PayForceMappingUpdateSweepBatch uses, run as whoever scheduled the sweep.
     *
     * @return the ids of paymentIds that were actually applied.
     */
    public static Set<Id> applyNow(Set<Id> paymentIds) {
        return applyCaptures(paymentIds);
    }

    /**
     * Queries only payments not yet marked Mapping_Applied__c, applies every decrement found, then
     * stamps Mapping_Applied__c on exactly the ones just applied - the guard that lets both callers
     * (the event subscriber and the sweep batch) run against the same payment without double-applying.
     *
     * @return the ids of the payments actually applied.
     */
    private static Set<Id> applyCaptures(Set<Id> paymentIds) {
        Set<Id> applied = new Set<Id>();
        if (paymentIds.isEmpty()) {
            return applied;
        }

        List<Payment__c> payments = [
            SELECT Id, Amount__c, Related_Record_Id__c
            FROM Payment__c
            WHERE Id IN :paymentIds AND Status__c = :STATUS_CAPTURED
                AND Related_Record_Id__c != null AND Mapping_Applied__c = false
        ];
        if (payments.isEmpty()) {
            return applied;
        }

        List<SObject> updates = new List<SObject>();
        Map<Schema.SObjectType, List<Payment__c>> byType = groupByTargetType(payments);
        for (Schema.SObjectType type : byType.keySet()) {
            applied.addAll(decrementsFor(type, byType.get(type), updates));
        }

        if (!updates.isEmpty()) {
            update updates;
        }
        if (!applied.isEmpty()) {
            List<Payment__c> markApplied = new List<Payment__c>();
            for (Id paymentId : applied) {
                markApplied.add(new Payment__c(Id = paymentId, Mapping_Applied__c = true));
            }
            update markApplied;
        }
        return applied;
    }

    /**
     * Every mapped-field decrement for one object type - appended to the shared updates list so the
     * caller issues one DML for every object type combined, not one per type.
     *
     * @return the ids of the payments this call actually queued a decrement for.
     */
    private static Set<Id> decrementsFor(Schema.SObjectType type, List<Payment__c> payments, List<SObject> updates) {
        Set<Id> appliedPaymentIds = new Set<Id>();
        String amountField = resolveAmountField(type);
        if (amountField == null) {
            return appliedPaymentIds;
        }

        Map<Id, Id> targetIdByPaymentId = new Map<Id, Id>();
        for (Payment__c payment : payments) {
            targetIdByPaymentId.put(payment.Id, safeId(payment.Related_Record_Id__c));
        }
        Map<Id, Decimal> runningTotalByTargetId = currentAmountsByTargetId(type, amountField, targetIdByPaymentId.values());

        // Totalled by target id first, and one SObject built per target - two payments raised
        // against the same record must not both add a same-id row to updates, which Database.update
        // (and plain update) refuses outright as "Duplicate id in list".
        Set<Id> touchedTargetIds = new Set<Id>();
        for (Payment__c payment : payments) {
            if (payment.Amount__c == null) {
                continue;
            }
            Id targetId = targetIdByPaymentId.get(payment.Id);
            if (!runningTotalByTargetId.containsKey(targetId)) {
                continue;
            }
            // Floored at zero: the mapped field is what is still owed, and an overpayment - several
            // links raised for more than the record's own starting figure, the ordinary result of
            // repeated testing against one record - must not read as a debt in the other direction.
            Decimal reduced = runningTotalByTargetId.get(targetId) - payment.Amount__c;
            runningTotalByTargetId.put(targetId, reduced < 0 ? 0 : reduced);
            touchedTargetIds.add(targetId);
            appliedPaymentIds.add(payment.Id);
        }

        for (Id targetId : touchedTargetIds) {
            SObject revisedTarget = type.newSObject(targetId);
            revisedTarget.put(amountField, runningTotalByTargetId.get(targetId));
            updates.add(revisedTarget);
        }
        return appliedPaymentIds;
    }

    // ------------------------------------------------------------------ refund side

    /**
     * Adds back whatever each payment's Total_Refunded__c gained since the last time this ran -
     * called synchronously, inline, right after a refund is recorded. See this class's own header on
     * why refunds do not need the event-based fallback the capture side does.
     *
     * @return the ids of paymentIds that were actually applied.
     */
    public static Set<Id> applyRefundsNow(Set<Id> paymentIds) {
        Set<Id> applied = new Set<Id>();
        if (paymentIds.isEmpty()) {
            return applied;
        }

        // SOQL cannot compare two fields of the same row to each other in a WHERE clause, so the
        // "has this payment refunded more than we have already added back" filter runs in Apex,
        // over every candidate that has refunded anything at all and is tied to a mapped record.
        List<Payment__c> candidates = [
            SELECT Id, Total_Refunded__c, Mapping_Refund_Applied__c, Related_Record_Id__c
            FROM Payment__c
            WHERE Id IN :paymentIds AND Related_Record_Id__c != null AND Total_Refunded__c > 0
        ];
        List<Payment__c> payments = new List<Payment__c>();
        for (Payment__c candidate : candidates) {
            Decimal alreadyApplied = candidate.Mapping_Refund_Applied__c == null ? 0 : candidate.Mapping_Refund_Applied__c;
            if (candidate.Total_Refunded__c > alreadyApplied) {
                payments.add(candidate);
            }
        }
        if (payments.isEmpty()) {
            return applied;
        }

        List<SObject> updates = new List<SObject>();
        List<Payment__c> markApplied = new List<Payment__c>();
        Map<Schema.SObjectType, List<Payment__c>> byType = groupByTargetType(payments);
        for (Schema.SObjectType type : byType.keySet()) {
            for (Payment__c payment : incrementsFor(type, byType.get(type), updates)) {
                applied.add(payment.Id);
                markApplied.add(payment);
            }
        }

        if (!updates.isEmpty()) {
            update updates;
        }
        if (!markApplied.isEmpty()) {
            update markApplied;
        }
        return applied;
    }

    /**
     * Every mapped-field increase for one object type, appended to the shared updates list.
     *
     * @return the Payment__c rows to stamp Mapping_Refund_Applied__c on, each already carrying the
     *         new running total for that field.
     */
    private static List<Payment__c> incrementsFor(Schema.SObjectType type, List<Payment__c> payments, List<SObject> updates) {
        List<Payment__c> markApplied = new List<Payment__c>();
        String amountField = resolveAmountField(type);
        if (amountField == null) {
            return markApplied;
        }

        Map<Id, Id> targetIdByPaymentId = new Map<Id, Id>();
        for (Payment__c payment : payments) {
            targetIdByPaymentId.put(payment.Id, safeId(payment.Related_Record_Id__c));
        }
        Map<Id, Decimal> runningTotalByTargetId = currentAmountsByTargetId(type, amountField, targetIdByPaymentId.values());

        Set<Id> touchedTargetIds = new Set<Id>();
        for (Payment__c payment : payments) {
            Id targetId = targetIdByPaymentId.get(payment.Id);
            if (!runningTotalByTargetId.containsKey(targetId)) {
                continue;
            }
            Decimal alreadyApplied = payment.Mapping_Refund_Applied__c == null ? 0 : payment.Mapping_Refund_Applied__c;
            Decimal delta = payment.Total_Refunded__c - alreadyApplied;
            runningTotalByTargetId.put(targetId, runningTotalByTargetId.get(targetId) + delta);
            touchedTargetIds.add(targetId);
            markApplied.add(new Payment__c(Id = payment.Id, Mapping_Refund_Applied__c = payment.Total_Refunded__c));
        }

        for (Id targetId : touchedTargetIds) {
            SObject revisedTarget = type.newSObject(targetId);
            revisedTarget.put(amountField, runningTotalByTargetId.get(targetId));
            updates.add(revisedTarget);
        }
        return markApplied;
    }

    // ------------------------------------------------------------------ shared

    private static Map<Schema.SObjectType, List<Payment__c>> groupByTargetType(List<Payment__c> payments) {
        Map<Schema.SObjectType, List<Payment__c>> byType = new Map<Schema.SObjectType, List<Payment__c>>();
        for (Payment__c payment : payments) {
            Id targetId = safeId(payment.Related_Record_Id__c);
            if (targetId == null) {
                continue;
            }
            Schema.SObjectType type = targetId.getSObjectType();
            if (type == null) {
                continue;
            }
            if (!byType.containsKey(type)) {
                byType.put(type, new List<Payment__c>());
            }
            byType.get(type).add(payment);
        }
        return byType;
    }

    /** The enabled mapping's amount field for this object type, or null if there is none usable. */
    private static String resolveAmountField(Schema.SObjectType type) {
        String objectApiName = type.getDescribe().getName();
        List<Payment_Object_Mapping__c> mappings = [
            SELECT Amount_Field_API_Name__c
            FROM Payment_Object_Mapping__c
            WHERE Object_API_Name__c = :objectApiName AND Is_Enabled__c = TRUE
            LIMIT 1
        ];
        if (mappings.isEmpty() || String.isBlank(mappings[0].Amount_Field_API_Name__c)) {
            return null;
        }
        String amountField = mappings[0].Amount_Field_API_Name__c;

        Schema.SObjectField field = type.getDescribe().fields.getMap().get(amountField.toLowerCase());
        if (field == null || !DECREMENTABLE_TYPES.contains(field.getDescribe().getType())) {
            return null;
        }
        return amountField;
    }

    /** The mapped field's current value on every target record, keyed by that record's own id. */
    private static Map<Id, Decimal> currentAmountsByTargetId(Schema.SObjectType type, String amountField, List<Id> targetIds) {
        Map<Id, Decimal> out = new Map<Id, Decimal>();
        String objectApiName = type.getDescribe().getName();
        Set<Id> uniqueTargetIds = new Set<Id>(targetIds);

        String soql = 'SELECT Id, ' + String.escapeSingleQuotes(amountField) +
            ' FROM ' + String.escapeSingleQuotes(objectApiName) + ' WHERE Id IN :uniqueTargetIds';
        for (SObject target : Database.query(soql)) {
            Object currentValue = target.get(amountField);
            out.put(target.Id, (currentValue instanceof Decimal) ? (Decimal) currentValue : 0);
        }
        return out;
    }

    private static Id safeId(String rawId) {
        if (String.isBlank(rawId)) {
            return null;
        }
        try {
            return Id.valueOf(rawId);
        } catch (Exception e) {
            return null;
        }
    }
}
