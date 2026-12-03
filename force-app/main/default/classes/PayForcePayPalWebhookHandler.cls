/**
 * PayForcePayPalWebhookHandler
 * ----------------------------
 * What a verified PayPal event means for a Payment__c - the same role
 * PayForceAuthorizeNetWebhookHandler plays for Authorize.Net, reading PayForcePayPalWebhookVerifier's
 * rebuilt body (event is already verified by the time this runs).
 *
 * WHAT DECIDES THE STATUS: THE RESOURCE'S OWN STATUS, PAIRED WITH THE EVENT NAME
 *   PAYMENT.CAPTURE.COMPLETED/DENIED read the capture's own status; PayPal's Orders v2 intent=CAPTURE
 *   flow already gives most payments a synchronous COMPLETED the moment PayForcePayPalAdapter.
 *   captureOrder returns, so this event is ordinarily a same-answer confirmation of what checkout
 *   already recorded - it matters most for a capture that later turns out PENDING and then resolves,
 *   or one an operator or a dispute changes outside this app entirely.
 *
 * WHY THIS PUBLISHES INSTEAD OF UPDATING Payment__c
 *   Same reason as Authorize.Net's handler: the router runs as whoever PayPal posts to, the site
 *   Guest User for this public endpoint, and a Guest cannot Edit a custom object. Publishing
 *   PayForce_Webhook__e and letting PayForceWebhookEventHandler (Automated Process) apply the move
 *   is the crossing every gateway here uses.
 *
 * DEDUPE
 *   Event_Id__c is paypal:<matched id>:<status>, so the same status for the same capture or dispute
 *   is applied once however many notifications announce it.
 *
 * UNVERIFIED
 *   CUSTOMER.DISPUTE.* matching by disputedTransactionId, and distinguishing a full PAYMENT.CAPTURE.
 *   REFUNDED from a partial one, are both read from PayPal's documented payload shape rather than a
 *   payload this app has actually received - see PayForcePayPalWebhookVerifier's own header. A
 *   refund or dispute this app itself initiated is recorded synchronously by PayForceRefundController
 *   regardless of this handler; this class mainly matters for one initiated on PayPal's own side.
 */
public without sharing class PayForcePayPalWebhookHandler implements PayForceWebhookHandler {

    private static final Integer EVENT_ID_MAX = 255; // PayForce_Webhook__e.Event_Id__c

    private static final Set<String> CAPTURE_COMPLETED = new Set<String>{ 'COMPLETED' };
    private static final Set<String> CAPTURE_DENIED = new Set<String>{ 'DENIED', 'FAILED' };
    private static final Integer PAYLOAD_MAX = 131072; // PayForce_Webhook__e.Payload__c

    public String handle(PayForceWebhookEvent event, Webhook_Route__mdt route) {
        String eventType = event.eventType;
        String merchantId = event.merchantKey;
        String resourceId = PayForceWebhookEvent.asText(event.dataValue('id'));
        String disputedId = PayForceWebhookEvent.asText(event.dataValue('disputedTransactionId'));
        String status = PayForceWebhookEvent.asText(event.dataValue('status'));

        String paymentStatus = paymentStatusFor(eventType, status);
        String matchedId = isDisputeEvent(eventType) && String.isNotBlank(disputedId) ? disputedId : resourceId;

        if (paymentStatus == null) {
            return 'PayPal event ' + eventType + (String.isBlank(status) ? '' : (' (' + status + ')')) +
                ': no change to make.';
        }
        if (String.isBlank(matchedId)) {
            throw new PayPalWebhookException('The verified event carries no capture or dispute id to match a payment on.');
        }
        if (String.isBlank(merchantId)) {
            throw new PayPalWebhookException('The verified event names no merchant, so no payment can be matched.');
        }

        Database.SaveResult published = EventBus.publish(new PayForce_Webhook__e(
            Merchant_Id__c = merchantId,
            Event_Id__c = truncate('paypal:' + matchedId + ':' + eventType, EVENT_ID_MAX),
            Event_Type__c = eventTypeFor(paymentStatus),
            Intent_Id__c = truncate(matchedId, EVENT_ID_MAX),
            Payment_Status__c = paymentStatus,
            Payload__c = truncate(event.rawBody, PAYLOAD_MAX)
        ));
        if (!published.isSuccess()) {
            throw new PayPalWebhookException(
                'The ' + paymentStatus + ' update for ' + matchedId + ' could not be queued: ' +
                published.getErrors()[0].getMessage()
            );
        }
        return 'Queued ' + paymentStatus + ' for ' + matchedId + ' (PayPal: ' + eventType + ').';
    }

    /**
     * The Payment__c.Status__c a PayPal event implies, or null to leave it alone. Null for anything
     * unfinished, unfamiliar, or already fully described by what checkout itself recorded.
     */
    @TestVisible
    private static String paymentStatusFor(String eventType, String resourceStatus) {
        if (String.isBlank(eventType)) {
            return null;
        }
        if ('PAYMENT.CAPTURE.COMPLETED'.equalsIgnoreCase(eventType)) {
            return 'Captured';
        }
        if ('PAYMENT.CAPTURE.DENIED'.equalsIgnoreCase(eventType)) {
            return 'Failed';
        }
        if ('PAYMENT.CAPTURE.REFUNDED'.equalsIgnoreCase(eventType)
            || 'PAYMENT.CAPTURE.REVERSED'.equalsIgnoreCase(eventType)) {
            return 'Refunded';
        }
        if ('CUSTOMER.DISPUTE.CREATED'.equalsIgnoreCase(eventType)) {
            return 'Disputed';
        }
        // PAYMENT.CAPTURE.PENDING, CUSTOMER.DISPUTE.RESOLVED, and anything else this app has not
        // modelled: still in flight, or resolved in a way with no Payment__c status of its own.
        return null;
    }

    private static Boolean isDisputeEvent(String eventType) {
        return String.isNotBlank(eventType) && eventType.startsWithIgnoreCase('CUSTOMER.DISPUTE.');
    }

    /** PayForce_Webhook__e.Event_Type__c, which PayForceWebhookEventHandler files onto the ledger's picklist. */
    private static String eventTypeFor(String paymentStatus) {
        if (paymentStatus == 'Captured') {
            return 'payment.captured';
        }
        if (paymentStatus == 'Disputed') {
            return 'chargeback.created';
        }
        if (paymentStatus == 'Refunded') {
            return 'refund.processed';
        }
        return 'payment.failed';
    }

    private static String truncate(String value, Integer maxLength) {
        if (value == null || value.length() <= maxLength) {
            return value;
        }
        return value.substring(0, maxLength);
    }

    public class PayPalWebhookException extends Exception {
    }
}
