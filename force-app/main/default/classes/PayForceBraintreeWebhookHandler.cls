/**
 * PayForceBraintreeWebhookHandler
 * -------------------------------
 * What a verified Braintree transaction notification means for a Payment__c (see
 * PayForceBraintreeWebhookVerifier - the delivery is already verified by the time this runs): reads the
 * transaction status Braintree itself reported and, when that moves the payment somewhere, hands the move
 * to the same pipeline Stripe's and Authorize.Net's webhooks use.
 *
 * WHAT THIS EXISTS FOR
 *   A Braintree ACH debit is accepted at checkout as SETTLEMENT_PENDING and recorded as Pending (see
 *   PayForceCheckoutController.persistBankPayment). It is Braintree's transaction_settled notification,
 *   a few business days later, that says the money moved - and transaction_settlement_declined that says
 *   the bank returned it. Card payments are already Captured by the automatic capture at checkout, so a
 *   settled notification for one changes nothing (same status, skipped by PayForceWebhookEventHandler).
 *
 * WHAT DECIDES THE STATUS: BRAINTREE'S TRANSACTION STATUS, NOT THE EVENT'S NAME
 *   The notification says something happened; the transaction status says where the money is now. Acting
 *   on the second means a late or repeated delivery can never move a payment backwards or promote it early.
 *
 * WHY THIS PUBLISHES INSTEAD OF UPDATING Payment__c
 *   The router runs as the site Guest User, which cannot Edit a custom object. PayForce_Webhook__e is the
 *   crossing every gateway here uses: PayForceWebhookEventHandler (Automated Process) matches the payment on
 *   merchant AND transaction id and moves it. Payment__c.Gateway_Transaction_Token__c holds Braintree's
 *   GraphQL transaction id, so that is what is published as the match key.
 *
 * DEDUPE
 *   The published Event_Id__c is braintree:<legacy id>:<status>, so one status for one transaction is
 *   applied once however many notifications announce it, and a later, different status is a new event.
 */
public without sharing class PayForceBraintreeWebhookHandler implements PayForceWebhookHandler {

    private static final Integer EVENT_ID_MAX = 255; // PayForce_Webhook__e.Event_Id__c
    private static final Integer PAYLOAD_MAX = 131072; // PayForce_Webhook__e.Payload__c

    public String handle(PayForceWebhookEvent event, Webhook_Route__mdt route) {
        String legacyId = PayForceWebhookEvent.asText(event.dataValue('transId'));
        String graphQlId = PayForceWebhookEvent.asText(event.dataValue('graphQlId'));
        String status = PayForceWebhookEvent.asText(event.dataValue('status'));
        String merchantId = event.merchantKey;

        if (String.isBlank(legacyId) || String.isBlank(graphQlId)) {
            throw new BraintreeWebhookException('The verified event carries no transaction id.');
        }

        String paymentStatus = paymentStatusFor(status);
        if (paymentStatus == null) {
            // Still in flight, or a state this app has no status for: nothing to move, and not an error.
            return 'Transaction ' + legacyId + ' is ' + status + ': no change to make.';
        }
        if (String.isBlank(merchantId)) {
            throw new BraintreeWebhookException('The verified event names no merchant, so no payment can be matched.');
        }

        Database.SaveResult published = EventBus.publish(new PayForce_Webhook__e(
            Merchant_Id__c = merchantId,
            Event_Id__c = truncate('braintree:' + legacyId + ':' + status, EVENT_ID_MAX),
            Event_Type__c = eventTypeFor(paymentStatus),
            Intent_Id__c = truncate(graphQlId, EVENT_ID_MAX),
            Payment_Status__c = paymentStatus,
            Payload__c = truncate(event.rawBody, PAYLOAD_MAX)
        ));
        if (!published.isSuccess()) {
            // Throwing records it against the delivery; the router still answers 200 (a retry would fail
            // the same way), and the ledger row is where a human finds out.
            throw new BraintreeWebhookException(
                'The ' + paymentStatus + ' update for transaction ' + legacyId + ' could not be queued: ' +
                published.getErrors()[0].getMessage()
            );
        }
        return 'Queued ' + paymentStatus + ' for transaction ' + legacyId + ' (Braintree: ' + status + ').';
    }

    /**
     * The Payment__c.Status__c a Braintree transaction status implies, or null to leave it alone.
     * Null is deliberate for anything unfinished or unfamiliar - it must not be forced by a guess.
     */
    @TestVisible
    private static String paymentStatusFor(String transactionStatus) {
        if (String.isBlank(transactionStatus)) {
            return null;
        }
        String status = transactionStatus.toLowerCase();
        if (status == 'settled') {
            return 'Captured';
        }
        if (status == 'settlement_declined' || status == 'failed' || status == 'processor_declined'
            || status == 'gateway_rejected') {
            return 'Failed';
        }
        if (status == 'voided') {
            return 'Voided';
        }
        return null;
    }

    /** PayForce_Webhook__e.Event_Type__c, which PayForceWebhookEventHandler files onto the ledger's picklist. */
    private static String eventTypeFor(String paymentStatus) {
        return paymentStatus == 'Captured' ? 'payment.captured' : 'payment.failed';
    }

    private static String truncate(String value, Integer maxLength) {
        if (value == null || value.length() <= maxLength) {
            return value;
        }
        return value.substring(0, maxLength);
    }

    public class BraintreeWebhookException extends Exception {
    }
}
