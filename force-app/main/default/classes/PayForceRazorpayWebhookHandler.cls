/**
 * PayForceRazorpayWebhookHandler
 * ------------------------------
 * What a verified Razorpay payment event means for a Payment__c (see PayForceRazorpayWebhookVerifier - the
 * delivery is already verified by the time this runs).
 *
 * WHAT THIS CLOSES
 *   Checkout records a Razorpay payment when the payer's browser reports back (confirmRazorpayPayment). A payer who
 *   pays and then closes the tab, loses their connection or has a browser crash never makes that call, so Razorpay
 *   has taken the money and nothing here knows. This is the other road to the same record.
 *
 * THE THREE CASES
 *   payment.captured / payment.authorized
 *     - A Payment__c with this payment id already exists (the normal case: checkout got there first). Nothing to
 *       record. If checkout left it Pending or Failed, Razorpay's word moves it to Captured the same way every other
 *       gateway's webhook does - published as PayForce_Webhook__e, because the router runs as the site Guest User
 *       and a Guest cannot Edit a custom object.
 *     - No Payment__c exists. Reconciled by PayForceRazorpayReconcileJob, which asks Razorpay for the order and
 *       payment, finds the link by the order's receipt, and records the payment. It runs a couple of minutes LATER
 *       on purpose: the webhook usually arrives while the payer's own confirm call is still in flight, and recording
 *       from both at once would count one payment twice.
 *   payment.failed
 *     - Razorpay lets the payer retry inside its window, so a failure is not the end of a link. Only a payment this
 *       app already holds as Pending is moved to Failed; otherwise there is nothing recorded to correct.
 *
 * DEDUPE
 *   Razorpay retries a delivery under the same event id, and the router's ledger drops one already processed.
 *   The published Event_Id__c is razorpay:<payment id>:<status>, so one status for one payment applies once.
 */
public without sharing class PayForceRazorpayWebhookHandler implements PayForceWebhookHandler {

    private static final Integer EVENT_ID_MAX = 255; // PayForce_Webhook__e.Event_Id__c
    private static final Integer PAYLOAD_MAX = 131072; // PayForce_Webhook__e.Payload__c

    public String handle(PayForceWebhookEvent event, Webhook_Route__mdt route) {
        String eventType = event.eventType;
        String paymentId = PayForceWebhookEvent.asText(event.dataValue('id'));
        String orderId = PayForceWebhookEvent.asText(event.dataValue('orderId'));
        String merchantId = event.merchantKey;
        String connectionId = PayForceWebhookEvent.asText(event.rootValue('connectionId'));

        if (String.isBlank(paymentId)) {
            throw new RazorpayWebhookException('The verified event carries no payment id.');
        }
        if (String.isBlank(merchantId)) {
            throw new RazorpayWebhookException('The verified event names no merchant, so no payment can be matched.');
        }

        Boolean captured = 'payment.captured'.equalsIgnoreCase(eventType);
        Boolean authorized = 'payment.authorized'.equalsIgnoreCase(eventType);
        Boolean failed = 'payment.failed'.equalsIgnoreCase(eventType);
        if (!captured && !authorized && !failed) {
            return 'Razorpay event ' + eventType + ': no change to make.';
        }

        Payment__c existing = paymentFor(merchantId, paymentId);

        if (failed) {
            if (existing != null && 'Pending'.equals(existing.Status__c)) {
                return publish(event, merchantId, paymentId, 'Failed', 'payment.failed');
            }
            return existing == null
                ? 'Payment ' + paymentId + ' failed at Razorpay and was never recorded here: nothing to correct.'
                : 'Payment ' + paymentId + ' failed at Razorpay but is ' + existing.Status__c + ' here: left alone.';
        }

        if (existing == null) {
            if (String.isBlank(orderId)) {
                return 'Payment ' + paymentId + ' names no order, so it cannot be tied to a link: no change to make.';
            }
            PayForceRazorpayReconcileJob.enqueue(merchantId, connectionId, orderId, paymentId);
            return 'Payment ' + paymentId + ' is not recorded yet: reconciliation queued.';
        }

        // Only a payment checkout left unfinished is moved, and only forward - a Refunded or Disputed payment
        // must never be pulled back to Captured by a late or repeated delivery.
        if (captured && ('Pending'.equals(existing.Status__c) || 'Failed'.equals(existing.Status__c)
            || 'Authorized'.equals(existing.Status__c))) {
            return publish(event, merchantId, paymentId, 'Captured', 'payment.captured');
        }
        return 'Payment ' + paymentId + ' is already ' + existing.Status__c + ': no change to make.';
    }

    /** The payment this app already holds for a Razorpay payment id, scoped to the merchant. */
    @TestVisible
    private static Payment__c paymentFor(String merchantId, String paymentId) {
        List<Payment__c> found = [
            SELECT Id, Status__c
            FROM Payment__c
            WHERE Merchant__c = :merchantId AND Gateway_Transaction_Token__c = :paymentId
            LIMIT 1
        ];
        return found.isEmpty() ? null : found[0];
    }

    private static String publish(
        PayForceWebhookEvent event, String merchantId, String paymentId, String paymentStatus, String webhookEventType
    ) {
        Database.SaveResult published = EventBus.publish(new PayForce_Webhook__e(
            Merchant_Id__c = merchantId,
            Event_Id__c = truncate('razorpay:' + paymentId + ':' + paymentStatus, EVENT_ID_MAX),
            Event_Type__c = webhookEventType,
            Intent_Id__c = truncate(paymentId, EVENT_ID_MAX),
            Payment_Status__c = paymentStatus,
            Payload__c = truncate(event.rawBody, PAYLOAD_MAX)
        ));
        if (!published.isSuccess()) {
            // Throwing records it against the delivery; the router still answers 200 (a retry would fail the
            // same way), and the ledger row is where a human finds out.
            throw new RazorpayWebhookException(
                'The ' + paymentStatus + ' update for payment ' + paymentId + ' could not be queued: ' +
                published.getErrors()[0].getMessage()
            );
        }
        return 'Queued ' + paymentStatus + ' for payment ' + paymentId + '.';
    }

    private static String truncate(String value, Integer maxLength) {
        if (value == null || value.length() <= maxLength) {
            return value;
        }
        return value.substring(0, maxLength);
    }

    public class RazorpayWebhookException extends Exception {
    }
}
