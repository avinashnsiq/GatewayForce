/**
 * The endpoint Stripe posts to.
 *
 * URL: /services/apexrest/gatewayforce/webhook/stripe/<merchantId>
 *
 * HOW A POST IS TRUSTED
 *   The body is treated as a rumour, never as a fact. Anyone on the internet can post here, so the
 *   payload is used for one thing only: to learn an event id. The handler then asks Stripe directly
 *   what that event says, using the merchant's own secret key out of the Named Credential, and acts
 *   solely on Stripe's answer. A forged body names an id Stripe has never heard of and is dropped.
 *
 *   This is deliberately not HMAC signature checking. Stripe signs with a webhook secret, and this
 *   app keeps secrets in the platform's encrypted credential store, which by design will not hand a
 *   value back to Apex. There is no way to compute the HMAC without first weakening where the
 *   secret lives. Calling Stripe back needs no shared secret and is stronger anyway: it survives a
 *   leaked signing secret, and a replayed body still resolves to the same immutable event.
 *
 * IDEMPOTENCE
 *   Stripe retries until it gets a 2xx, and will happily deliver the same event twice. Every event
 *   is recorded against its Stripe id and a repeat is answered 200 and marked Duplicate, because a
 *   webhook that 500s on a retry is a webhook Stripe keeps hammering.
 *
 * WHY IT ALWAYS ANSWERS 200 ONCE THE EVENT IS REAL
 *   A non-2xx tells Stripe to try again. If our own processing is what broke, retrying will break
 *   the same way, so the failure is written to Processing_Error__c for a human and the delivery is
 *   acknowledged. Only an unverifiable or malformed request gets a 4xx.
 */
@RestResource(urlMapping='/gatewayforce/webhook/stripe/*')
global without sharing class PayForceWebhookResource {

    /*
     * without sharing is load bearing. Stripe posts as the site guest user, which owns nothing and
     * can see nothing through sharing. Authorisation here is not the running user, it is the
     * callback to Stripe: nothing is written until Stripe itself confirms the event.
     */

    private static final Integer PAYLOAD_MAX = 131072; // Raw_Payload__c
    private static final Integer ERROR_MAX = 32768; // Processing_Error__c
    private static final Integer EVENT_ID_MAX = 255; // External_Event_Id__c

    /** Stripe event type to the Event_Type__c picklist. Anything else is filed as Other. */
    private static final Map<String, String> EVENT_TYPE = new Map<String, String>{
        'payment_intent.amount_capturable_updated' => 'payment.authorized',
        'payment_intent.succeeded' => 'payment.captured',
        'payment_intent.payment_failed' => 'payment.failed',
        'payment_intent.canceled' => 'payment.failed',
        'charge.refunded' => 'refund.processed',
        'refund.created' => 'refund.processed',
        'charge.dispute.created' => 'chargeback.created',
        'payout.paid' => 'payout.settled'
    };

    @HttpPost
    global static void handle() {
        RestRequest req = RestContext.request;
        RestResponse res = RestContext.response;
        res.addHeader('Content-Type', 'application/json');

        String body = (req.requestBody == null) ? null : req.requestBody.toString();
        String merchantParam = suffixOf(req);

        Id merchantId;
        try {
            merchantId = (Id) merchantParam;
        } catch (Exception e) {
            reply(res, 400, 'The webhook URL must end in a merchant id.');
            return;
        }

        String claimedEventId = eventIdFrom(body);
        if (String.isBlank(claimedEventId)) {
            reply(res, 400, 'No event id in the payload.');
            return;
        }

        // Cheap and before the callout: a retry never reaches Stripe twice.
        List<Webhook_Event__c> seen = [
            SELECT Id, Processing_Status__c
            FROM Webhook_Event__c
            WHERE External_Event_Id__c = :claimedEventId
            LIMIT 1
        ];
        if (!seen.isEmpty()) {
            reply(res, 200, 'Already handled.');
            return;
        }

        Gateway_Connection__c gateway;
        try {
            gateway = PayForceGatewayService.resolveActiveGateway(merchantId);
        } catch (Exception e) {
            reply(res, 404, 'That merchant has no active gateway connection.');
            return;
        }

        // Every write happens after this line, so the callout limit is never tripped by prior DML.
        Map<String, Object> event = PayForceStripeAdapter.fetchEvent(
            gateway.Named_Credential_API_Name__c, claimedEventId
        );
        if (event == null) {
            reply(res, 401, 'Stripe does not recognise that event.');
            return;
        }

        Webhook_Event__c row = new Webhook_Event__c(
            External_Event_Id__c = truncate(claimedEventId, EVENT_ID_MAX),
            Event_Type__c = mapType(str(event.get('type'))),
            Raw_Payload__c = truncate(JSON.serialize(event), PAYLOAD_MAX),
            Received_Date__c = System.now(),
            // Verified against Stripe rather than against a signature, which is the stronger of
            // the two checks and the reason this is true without an HMAC ever being computed.
            Signature_Valid__c = true,
            Processing_Status__c = 'Received'
        );

        try {
            apply(event, merchantId, row);
            row.Processing_Status__c = 'Processed';
        } catch (Exception e) {
            row.Processing_Status__c = 'Failed';
            row.Processing_Error__c = truncate(e.getTypeName() + ': ' + e.getMessage(), ERROR_MAX);
        }

        try {
            insert row;
        } catch (Exception e) {
            // A unique index losing a race with a simultaneous retry lands here. The other delivery
            // recorded it, so this one has nothing left to do.
            reply(res, 200, 'Already handled.');
            return;
        }
        reply(res, 200, 'ok');
    }

    // ------------------------------------------------------------------ effects

    /**
     * Moves the Payment to match what Stripe now says. The PaymentIntent id is the join: it is what
     * authorize() stored in Gateway_Transaction_Token__c.
     */
    private static void apply(Map<String, Object> event, Id merchantId, Webhook_Event__c row) {
        Map<String, Object> eventObject = objectOf(event);
        if (eventObject == null) {
            return;
        }

        String intentId = intentIdFrom(eventObject);
        if (String.isBlank(intentId)) {
            return;
        }

        List<Payment__c> payments = [
            SELECT Id, Status__c
            FROM Payment__c
            WHERE Merchant__c = :merchantId AND Gateway_Transaction_Token__c = :intentId
            LIMIT 1
        ];
        if (payments.isEmpty()) {
            return;
        }

        Payment__c payment = payments[0];
        row.Payment__c = payment.Id;

        String status = statusFor(str(event.get('type')), eventObject);
        if (status == null || status == payment.Status__c) {
            return;
        }
        payment.Status__c = status;
        if (status == 'Captured') {
            payment.Processed_Date__c = System.now();
        }
        update payment;
    }

    /** The Payment__c.Status__c a Stripe event implies, or null to leave the record alone. */
    private static String statusFor(String stripeType, Map<String, Object> eventObject) {
        if (stripeType == 'payment_intent.succeeded') {
            return 'Captured';
        }
        if (stripeType == 'payment_intent.amount_capturable_updated') {
            return 'Authorized';
        }
        if (stripeType == 'payment_intent.payment_failed') {
            return 'Failed';
        }
        if (stripeType == 'payment_intent.canceled') {
            return 'Voided';
        }
        if (stripeType == 'charge.dispute.created') {
            return 'Disputed';
        }
        if (stripeType == 'charge.refunded') {
            // Stripe says how much went back, so a part refund is not reported as a whole one.
            Object refunded = eventObject.get('amount_refunded');
            Object total = eventObject.get('amount');
            if (refunded != null && total != null && String.valueOf(refunded) == String.valueOf(total)) {
                return 'Refunded';
            }
            return 'Partially Refunded';
        }
        return null;
    }

    // ------------------------------------------------------------------ payload reading

    /** The URL text after the mapped path, which is where the merchant id lives. */
    private static String suffixOf(RestRequest req) {
        String uri = (req == null || req.requestURI == null) ? '' : req.requestURI;
        Integer cut = uri.lastIndexOf('/');
        return (cut < 0 || cut == uri.length() - 1) ? null : uri.substring(cut + 1);
    }

    /**
     * The only thing read from the untrusted body. Everything else comes from Stripe's own answer.
     */
    private static String eventIdFrom(String body) {
        if (String.isBlank(body)) {
            return null;
        }
        try {
            Object parsed = JSON.deserializeUntyped(body);
            if (!(parsed instanceof Map<String, Object>)) {
                return null;
            }
            return str(((Map<String, Object>) parsed).get('id'));
        } catch (Exception e) {
            return null;
        }
    }

    private static Map<String, Object> objectOf(Map<String, Object> event) {
        Object data = event.get('data');
        if (!(data instanceof Map<String, Object>)) {
            return null;
        }
        Object eventObject = ((Map<String, Object>) data).get('object');
        return (eventObject instanceof Map<String, Object>) ? (Map<String, Object>) eventObject : null;
    }

    /**
     * A PaymentIntent carries its own id; a Charge or Dispute points at one. Both shapes arrive on
     * this endpoint, so both are handled.
     */
    private static String intentIdFrom(Map<String, Object> eventObject) {
        String id = str(eventObject.get('id'));
        if (String.isNotBlank(id) && id.startsWith('pi_')) {
            return id;
        }
        String linked = str(eventObject.get('payment_intent'));
        return String.isNotBlank(linked) ? linked : null;
    }

    private static String mapType(String stripeType) {
        String mapped = (stripeType == null) ? null : EVENT_TYPE.get(stripeType);
        return (mapped == null) ? 'Other' : mapped;
    }

    // ------------------------------------------------------------------ plumbing

    private static void reply(RestResponse res, Integer code, String message) {
        res.statusCode = code;
        res.responseBody = Blob.valueOf(JSON.serialize(new Map<String, Object>{ 'message' => message }));
    }

    private static String str(Object value) {
        return (value == null) ? null : String.valueOf(value);
    }

    private static String truncate(String value, Integer maxLength) {
        if (value == null || value.length() <= maxLength) {
            return value;
        }
        return value.substring(0, maxLength);
    }
}