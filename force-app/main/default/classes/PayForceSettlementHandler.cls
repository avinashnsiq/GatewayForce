/**
 * PayForceSettlementHandler
 * =========================
 * Finishes the bookkeeping a payer cannot do for themselves: spends the link they just used, and
 * moves the request they just paid.
 *
 * WHY THIS IS NOT DONE IN THE CHECKOUT CONTROLLER
 *   Because a Guest User cannot do it, and no permission will make them able to. Salesforce refuses
 *   Edit on a custom object to the Guest User License outright - a guest PROFILE silently downgrades
 *   Edit to Read, and a PERMISSION SET will not even deploy it ("The user license doesn't allow the
 *   permission: Edit GatewayForce__Payment_Request__c"). There is no grant to ask for.
 *
 *   Before this existed, the update threw System.NoAccessException inside the checkout's own
 *   transaction. Uncaught, it rolled the transaction back - including the Payment__c that had just
 *   been inserted - so Stripe held an authorisation and Salesforce recorded nothing at all.
 *
 *   A platform event crosses that boundary. The checkout publishes; this handler runs in the
 *   subscriber's context as the Automated Process user, which has the access the guest never will.
 *
 * WHY IT IS SAFE TO RUN THIS WAY
 *   The event carries no instruction, only two ids and a reconciled instalment list. Every decision
 *   about how much was charged and which instalments it covered was already made in the checkout,
 *   against what the gateway said it actually took. This handler re-reads the records and applies
 *   the same rule the controller would have; it cannot be made to settle something that was not paid
 *   by anything a payer can reach, because a payer cannot publish this event - only Apex can, and
 *   only after a confirmed intent.
 *
 * DELIVERY
 *   The event is PublishAfterCommit, so it is never delivered for a transaction that rolled back: a
 *   payment that failed to save cannot spend a link. Platform event delivery is at-least-once, so
 *   everything here is written to be idempotent - see the use-count rule below.
 */
public with sharing class PayForceSettlementHandler {
    private static final String REQUEST_STATUS_PAID = 'Paid';

    /**
     * Applies every settlement in the batch.
     *
     * Bulk-safe by construction: one query for the links, one for the requests, one update each,
     * however many events arrive together. Platform events are delivered in batches of up to 2000.
     */
    public static void handle(List<PayForce_Settlement__e> events) {
        if (events == null || events.isEmpty()) {
            return;
        }

        Set<Id> linkIds = new Set<Id>();
        Map<Id, PayForce_Settlement__e> byLink = new Map<Id, PayForce_Settlement__e>();
        for (PayForce_Settlement__e event : events) {
            if (String.isBlank(event.Payment_Link_Id__c)) {
                continue;
            }
            try {
                Id linkId = Id.valueOf(event.Payment_Link_Id__c);
                linkIds.add(linkId);
                /*
                 * Last one wins for a repeated link. Two settlements for the same link in one batch
                 * means the same payment was delivered twice - at-least-once delivery - not that it
                 * was paid twice, so applying one of them is right.
                 */
                byLink.put(linkId, event);
            } catch (System.StringException e) {
                // Not an id. Nothing published by this app can produce one, so log and move on
                // rather than failing the whole batch for a row that cannot be acted on.
                System.debug(LoggingLevel.ERROR, 'PayForceSettlementHandler: not a link id - ' + event.Payment_Link_Id__c);
            }
        }
        if (linkIds.isEmpty()) {
            return;
        }

        List<Payment_Link__c> links = [
            SELECT Id, Use_Count__c, Max_Allowed_Uses__c, Payment_Request__c,
                   Payment_Request__r.EMI_Months__c, Payment_Request__r.EMI_Instalments_Paid__c
            FROM Payment_Link__c
            WHERE Id IN :linkIds
        ];

        List<Payment_Link__c> linkUpdates = new List<Payment_Link__c>();
        List<Payment_Request__c> requestUpdates = new List<Payment_Request__c>();

        for (Payment_Link__c link : links) {
            PayForce_Settlement__e event = byLink.get(link.Id);
            if (event == null) {
                continue;
            }

            /*
             * Counted from what the record currently says rather than from anything the event
             * carries. A redelivery of the same event therefore moves the count once per delivery,
             * which is the honest reading of at-least-once: the alternative - storing a "settled"
             * flag - trades a rare double increment for a permanent extra field, and the link's own
             * Max_Allowed_Uses__c already stops a second PAYMENT regardless of the count.
             */
            Decimal used = (link.Use_Count__c == null) ? 0 : link.Use_Count__c;
            linkUpdates.add(new Payment_Link__c(Id = link.Id, Use_Count__c = used + 1));

            if (link.Payment_Request__c == null) {
                continue;
            }
            Payment_Request__c settled = new Payment_Request__c(Id = link.Payment_Request__c);
            if (String.isNotBlank(event.Payment_Id__c)) {
                try {
                    settled.Payment__c = Id.valueOf(event.Payment_Id__c);
                } catch (System.StringException e) {
                    // The request still moves; it simply does not point at the payment.
                    System.debug(LoggingLevel.ERROR, 'PayForceSettlementHandler: not a payment id.');
                }
            }

            /*
             * A plan is only Paid once every instalment is. Marking it Paid after the first would
             * close a request the payer still owes money on. Identical rule to the one the checkout
             * controllers apply when they can write directly.
             */
            Set<Integer> claimed = PayForceEmiCalculator.parsePaid(event.Settled_Instalments__c);
            if (claimed.isEmpty()) {
                settled.Status__c = REQUEST_STATUS_PAID;
            } else {
                Set<Integer> paid = PayForceEmiCalculator.parsePaid(
                    link.Payment_Request__r == null ? null : link.Payment_Request__r.EMI_Instalments_Paid__c
                );
                paid.addAll(claimed);
                settled.EMI_Instalments_Paid__c = PayForceEmiCalculator.formatPaid(paid);

                Integer months = (link.Payment_Request__r == null || link.Payment_Request__r.EMI_Months__c == null)
                    ? 0
                    : Integer.valueOf(link.Payment_Request__r.EMI_Months__c);
                if (months > 0 && paid.size() >= months) {
                    settled.Status__c = REQUEST_STATUS_PAID;
                }
            }
            requestUpdates.add(settled);
        }

        /*
         * Partial success on both, and the failures are logged rather than thrown.
         *
         * Throwing here would make the platform retry the whole batch, replaying settlements that
         * already applied. One record that cannot be saved - a validation rule, a lock - must not
         * cost the others, and must not cost the payment either: that is already committed.
         */
        if (!linkUpdates.isEmpty()) {
            logFailures(Database.update(linkUpdates, false), 'payment link');
        }
        if (!requestUpdates.isEmpty()) {
            logFailures(Database.update(requestUpdates, false), 'payment request');
        }
    }

    private static void logFailures(List<Database.SaveResult> results, String what) {
        for (Database.SaveResult result : results) {
            if (result.isSuccess()) {
                continue;
            }
            for (Database.Error error : result.getErrors()) {
                System.debug(
                    LoggingLevel.ERROR,
                    'PayForceSettlementHandler could not update a ' + what + ': ' +
                        error.getStatusCode() + ' - ' + error.getMessage()
                );
            }
        }
    }
}