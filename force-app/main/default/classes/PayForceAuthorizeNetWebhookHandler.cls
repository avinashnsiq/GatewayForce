/**
 * PayForceAuthorizeNetWebhookHandler
 * ----------------------------------
 * What an Authorize.Net payment event means for a Payment__c: reads the status Authorize.Net itself
 * reported for the transaction (see PayForceAuthorizeNetWebhookVerifier - the event is already
 * verified by the time this runs) and, when that status moves the payment somewhere, hands the move to
 * the same pipeline Stripe's webhook uses.
 *
 * WHAT DECIDES THE STATUS: AUTHORIZE.NET'S TRANSACTION STATUS, NOT THE EVENT'S NAME
 *   The event says something happened; the transaction status says where the money is now. Acting on
 *   the second means a late, repeated or out-of-order delivery can never move a payment backwards or
 *   promote it early. The mapping is paymentStatusFor.
 *
 *   capturedPendingSettlement is Captured, and that is Authorize.Net's own word for it, not a
 *   shortcut: it is the state a captured card is in the moment it is captured, and an eCheck reports
 *   the same one as soon as the debit has been submitted. For a bank debit it means "taken and sent
 *   to the bank network", not "cleared" - a return can still follow days later.
 *
 * WHY THIS PUBLISHES INSTEAD OF UPDATING Payment__c
 *   The router runs as whoever the gateway posts as - the site Guest User, for a public endpoint - and
 *   a Guest User cannot Edit a custom object; no permission will grant it. PayForce_Webhook__e is the
 *   crossing PayForceWebhookResourceGuest already uses for Stripe: publish here, and
 *   PayForceWebhookEventHandler (Automated Process) matches the payment on merchant AND transaction id
 *   and moves it. A Guest can create that event, which is all this needs.
 *
 * DEDUPE
 *   The published Event_Id__c is authorizenet:<transId>:<status>, so the same status for the same
 *   transaction is applied once however many notifications announce it, and a later, different
 *   status is a new event.
 */
public without sharing class PayForceAuthorizeNetWebhookHandler implements PayForceWebhookHandler {

    private static final Integer EVENT_ID_MAX = 255; // PayForce_Webhook__e.Event_Id__c
    private static final Integer PAYLOAD_MAX = 131072; // PayForce_Webhook__e.Payload__c

    public String handle(PayForceWebhookEvent event, Webhook_Route__mdt route) {
        String transactionId = PayForceWebhookEvent.asText(event.dataValue('transId'));
        String status = PayForceWebhookEvent.asText(event.dataValue('transactionStatus'));
        String merchantId = event.merchantKey;

        if (String.isBlank(transactionId)) {
            throw new AuthorizeNetWebhookException('The verified event carries no transaction id.');
        }

        String paymentStatus = paymentStatusFor(status);
        if (paymentStatus == null) {
            // Still in flight (or a state this app has no status for): nothing to move, and not an error.
            return 'Transaction ' + transactionId + ' is ' + status + ': no change to make.';
        }
        if (String.isBlank(merchantId)) {
            throw new AuthorizeNetWebhookException('The verified event names no merchant, so no payment can be matched.');
        }

        Database.SaveResult published = EventBus.publish(new PayForce_Webhook__e(
            Merchant_Id__c = merchantId,
            Event_Id__c = truncate('authorizenet:' + transactionId + ':' + status, EVENT_ID_MAX),
            Event_Type__c = eventTypeFor(paymentStatus),
            Intent_Id__c = truncate(transactionId, EVENT_ID_MAX),
            Payment_Status__c = paymentStatus,
            Payload__c = truncate(event.rawBody, PAYLOAD_MAX)
        ));
        if (!published.isSuccess()) {
            // Throwing records it against the delivery; the router still answers 200 (a retry would fail
            // the same way), and the ledger row is where a human finds out.
            throw new AuthorizeNetWebhookException(
                'The ' + paymentStatus + ' update for transaction ' + transactionId + ' could not be queued: ' +
                published.getErrors()[0].getMessage()
            );
        }
        return 'Queued ' + paymentStatus + ' for transaction ' + transactionId + ' (Authorize.Net: ' + status + ').';
    }

    /**
     * The Payment__c.Status__c an Authorize.Net transaction status implies, or null to leave it alone.
     *
     * Null is deliberate for anything unfinished or unfamiliar: a held-for-review transaction, or one
     * whose status this app has never modelled, must not be forced into a status by a guess.
     */
    @TestVisible
    private static String paymentStatusFor(String transactionStatus) {
        if (String.isBlank(transactionStatus)) {
            return null;
        }
        if (transactionStatus == 'capturedPendingSettlement' || transactionStatus == 'settledSuccessfully') {
            return 'Captured';
        }
        if (transactionStatus == 'declined' || transactionStatus == 'failedReview'
            || transactionStatus == 'returnedItem' || transactionStatus == 'generalError'
            || transactionStatus == 'communicationError' || transactionStatus == 'settlementError'
            || transactionStatus == 'expired') {
            return 'Failed';
        }
        if (transactionStatus == 'voided') {
            return 'Voided';
        }
        if (transactionStatus == 'chargeback') {
            return 'Disputed';
        }
        return null;
    }

    /** PayForce_Webhook__e.Event_Type__c, which PayForceWebhookEventHandler files onto the ledger's picklist. */
    private static String eventTypeFor(String paymentStatus) {
        if (paymentStatus == 'Captured') {
            return 'payment.captured';
        }
        if (paymentStatus == 'Disputed') {
            return 'chargeback.created';
        }
        return 'payment.failed';
    }

    private static String truncate(String value, Integer maxLength) {
        if (value == null || value.length() <= maxLength) {
            return value;
        }
        return value.substring(0, maxLength);
    }

    public class AuthorizeNetWebhookException extends Exception {
    }
}
