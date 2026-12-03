/**
 * PayForceWebhookEventHandler
 * ===========================
 * Writes what a confirmed Stripe event means: one Webhook_Event__c ledger row, and the Payment__c
 * moved to the status Stripe now reports.
 *
 * WHY THIS IS NOT DONE IN THE ENDPOINT
 *   PayForceWebhookResourceGuest runs as the site Guest User, because that is who an anonymous POST is.
 *   The guest has no access to Webhook_Event__c - a query on it fails with "sObject type
 *   'Webhook_Event__c' is not supported" - and the Guest User License refuses Edit on a custom
 *   object outright, so it could never move a Payment__c either. without sharing lifts neither.
 *   Same boundary, same crossing as PayForceSettlementHandler: the endpoint publishes, and this
 *   runs in the subscriber's context as the Automated Process user.
 *
 * WHY IT IS SAFE TO RUN THIS WAY
 *   The event carries conclusions, not a payload to interpret. The endpoint has already asked
 *   Stripe what the event says and decided the status from Stripe's answer; only Apex can publish
 *   this event, and only after that confirmation. The payment is still matched on merchant AND
 *   intent here, so an event cannot move another merchant's payment.
 *
 * IDEMPOTENCE
 *   Stripe redelivers, and platform events are at-least-once. An event id already in the ledger is
 *   skipped whole - no second row, no second update - and the unique index on External_Event_Id__c
 *   settles any race between two batches.
 */
public without sharing class PayForceWebhookEventHandler {

    private static final Integer ERROR_MAX = 32768; // Processing_Error__c

    /** Bulk-safe: one ledger query, one payment query, one update and one insert per batch. */
    public static void handle(List<PayForce_Webhook__e> events) {
        if (events == null || events.isEmpty()) {
            return;
        }

        // Last one wins for a repeated id: the same event delivered twice, not two events.
        Map<String, PayForce_Webhook__e> byEventId = new Map<String, PayForce_Webhook__e>();
        for (PayForce_Webhook__e event : events) {
            if (String.isNotBlank(event.Event_Id__c)) {
                byEventId.put(event.Event_Id__c, event);
            }
        }
        for (Webhook_Event__c seen : [
            SELECT External_Event_Id__c
            FROM Webhook_Event__c
            WHERE External_Event_Id__c IN :byEventId.keySet()
        ]) {
            byEventId.remove(seen.External_Event_Id__c);
        }
        if (byEventId.isEmpty()) {
            return;
        }

        Set<String> intentIds = new Set<String>();
        for (PayForce_Webhook__e event : byEventId.values()) {
            if (String.isNotBlank(event.Intent_Id__c)) {
                intentIds.add(event.Intent_Id__c);
            }
        }
        // Keyed on merchant and intent together, which is the match the endpoint always made.
        Map<String, Payment__c> payments = new Map<String, Payment__c>();
        if (!intentIds.isEmpty()) {
            for (Payment__c payment : [
                SELECT Id, Status__c, Merchant__c, Gateway_Transaction_Token__c, Payment_Link__c,
                       Gateway_Connection__r.Gateway_Name__c
                FROM Payment__c
                WHERE Gateway_Transaction_Token__c IN :intentIds
            ]) {
                payments.put(keyOf(payment.Merchant__c, payment.Gateway_Transaction_Token__c), payment);
            }
        }

        List<Webhook_Event__c> rows = new List<Webhook_Event__c>();
        List<Payment__c> paymentUpdates = new List<Payment__c>();
        List<Webhook_Event__c> rowOfUpdate = new List<Webhook_Event__c>();
        /*
         * Payments reaching Captured from Pending, not from Authorized. Every other transition
         * already spent its link and marked its request Paid synchronously at checkout time (see
         * PayForceCheckoutController.persistOutcome), because something was authorised or held
         * then. Pending means nothing was - ACH microdeposit verification, so far the only path
         * that records a payment before Stripe has actually taken anything - and this is the first
         * moment Stripe has said the money moved. See PayForceCheckoutController.pendingVerification.
         */
        List<PayForce_Settlement__e> settlementsToApply = new List<PayForce_Settlement__e>();

        for (PayForce_Webhook__e event : byEventId.values()) {
            Webhook_Event__c row = new Webhook_Event__c(
                External_Event_Id__c = event.Event_Id__c,
                Event_Type__c = event.Event_Type__c,
                Raw_Payload__c = event.Payload__c,
                Received_Date__c = System.now(),
                // Verified against Stripe rather than against a signature, which is the stronger of
                // the two checks and the reason this is true without an HMAC ever being computed.
                Signature_Valid__c = true,
                Processing_Status__c = 'Processed'
            );
            rows.add(row);

            Payment__c payment = payments.get(keyOf(event.Merchant_Id__c, event.Intent_Id__c));
            if (payment == null) {
                continue;
            }
            row.Payment__c = payment.Id;

            String status = event.Payment_Status__c;
            if (String.isBlank(status) || status == payment.Status__c) {
                continue;
            }
            String previousStatus = payment.Status__c;
            // Later events in the batch compare against what this one leaves behind.
            payment.Status__c = status;
            Payment__c change = new Payment__c(Id = payment.Id, Status__c = status);
            if (status == 'Captured') {
                change.Processed_Date__c = System.now();
            }
            paymentUpdates.add(change);
            rowOfUpdate.add(row);

            /*
             * Not for Authorize.Net. A Stripe payment sits Pending because nothing has happened yet, so
             * the link is still live and this is the moment to spend it. An Authorize.Net bank debit is
             * Pending because it was accepted but not yet reported captured, and its link was spent when
             * it was accepted (PayForceCheckoutController.persistBankPayment) - spending it again here
             * would count one payment twice.
             */
            // Braintree's ACH debit is the same shape: accepted (and the link spent) at checkout, Pending until settled.
            Boolean linkAlreadySpent = payment.Gateway_Connection__r != null
                && (PayForceGatewayService.AUTHORIZE_NET_GATEWAY_NAME.equalsIgnoreCase(payment.Gateway_Connection__r.Gateway_Name__c)
                    || PayForceBraintreeAdapter.GATEWAY_NAME.equalsIgnoreCase(payment.Gateway_Connection__r.Gateway_Name__c));
            if ('Captured'.equals(status) && 'Pending'.equals(previousStatus) && payment.Payment_Link__c != null
                    && !linkAlreadySpent) {
                settlementsToApply.add(new PayForce_Settlement__e(
                    Payment_Link_Id__c = payment.Payment_Link__c,
                    Payment_Id__c = payment.Id
                ));
            }
        }

        /*
         * Partial success, and a failure is written to the ledger rather than thrown. Throwing
         * would make the platform retry the whole batch; a payment that cannot be saved - a
         * validation rule, a lock - must not cost the others, and is left for a human to read.
         */
        List<Database.SaveResult> results = Database.update(paymentUpdates, false);
        for (Integer i = 0; i < results.size(); i++) {
            if (results[i].isSuccess()) {
                continue;
            }
            Database.Error error = results[i].getErrors()[0];
            rowOfUpdate[i].Processing_Status__c = 'Failed';
            rowOfUpdate[i].Processing_Error__c =
                (error.getStatusCode() + ': ' + error.getMessage()).left(ERROR_MAX);
        }

        // A unique index losing a race with a simultaneous batch fails here. The other batch
        // recorded it, so this one has nothing left to do.
        for (Database.SaveResult result : Database.insert(rows, false)) {
            if (!result.isSuccess()) {
                System.debug(LoggingLevel.ERROR,
                    'PayForceWebhookEventHandler could not record an event: ' + result.getErrors()[0].getMessage());
            }
        }

        /*
         * Best-effort, same reasoning as everywhere else in this class: a settlement failure must
         * never roll back the Payment__c/Webhook_Event__c writes above, which have already recorded
         * the truth of what Stripe reported. PayForceSettlementHandler.handle() already catches and
         * logs its own DML failures rather than throwing, so this is a safety net for anything else.
         */
        if (!settlementsToApply.isEmpty()) {
            try {
                PayForceSettlementHandler.handle(settlementsToApply);
            } catch (Exception e) {
                System.debug(LoggingLevel.ERROR,
                    'PayForceWebhookEventHandler could not settle ' + settlementsToApply.size() +
                        ' verified ACH payment(s): ' + e.getTypeName() + ': ' + e.getMessage());
            }
        }
    }

    private static String keyOf(String merchantId, String intentId) {
        if (String.isBlank(merchantId) || String.isBlank(intentId)) {
            return null;
        }
        try {
            // Through Id so a 15-character id and its 18-character form are the same merchant.
            return String.valueOf(Id.valueOf(merchantId)) + '|' + intentId;
        } catch (System.StringException e) {
            return null;
        }
    }
}
