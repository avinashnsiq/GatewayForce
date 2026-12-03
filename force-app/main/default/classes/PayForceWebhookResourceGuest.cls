/**
 * The endpoint Stripe posts to.
 *
 * URL: /services/apexrest/GatewayForce/gatewayforce/webhook/stripe/<merchantId>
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
 * ONE URL FOR BOTH ONE-TIME AND RECURRING EVENTS
 *   A merchant configures exactly one Stripe webhook endpoint - this one - because asking a
 *   non-technical admin to register and keep two in sync is a support ticket waiting to happen.
 *   Everything Stripe can send here is routed by its own event type, once verified: the five events
 *   a subscription raises (RECURRING_EVENT_TYPES) publish PayForce_Recurring_Webhook__e; every other
 *   event keeps publishing PayForce_Webhook__e exactly as it always did. Nothing about the URL or
 *   the merchant's Stripe configuration changes when a merchant turns on recurring payments.
 *
 * WHO DOES THE WRITING
 *   Not this class. Stripe posts as the site Guest User, which cannot see Webhook_Event__c and can
 *   never edit a Payment__c or Recurring_Payment__c, so a confirmed event is only ever published as
 *   a platform event. PayForceWebhookEventHandler and PayForceRecurringWebhookEventHandler write the
 *   ledger row and move the record as Automated Process, each off its own event.
 *
 * IDEMPOTENCE
 *   Stripe retries until it gets a 2xx, and will happily deliver the same event twice. The handler
 *   records every event against its Stripe id and skips a repeat, so a redelivery is answered 200
 *   and changes nothing.
 *
 * WHY IT ALWAYS ANSWERS 200 ONCE THE EVENT IS REAL
 *   A non-2xx tells Stripe to try again. If our own processing is what broke, retrying will break
 *   the same way, so the failure is written to Processing_Error__c for a human and the delivery is
 *   acknowledged. Only an unverifiable or malformed request gets a 4xx.
 */
@RestResource(urlMapping='/gatewayforce/webhook/stripe/*')
global without sharing class PayForceWebhookResourceGuest {

    /*
     * without sharing is load bearing. Stripe posts as the site guest user, which owns nothing and
     * can see nothing through sharing. Authorisation here is not the running user, it is the
     * callback to Stripe: nothing is written until Stripe itself confirms the event.
     */

    private static final Integer PAYLOAD_MAX = 131072; // Raw_Payload__c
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

    /**
     * The five events a Stripe subscription raises - see PayForceRecurringWebhookEventHandler.apply
     * for what each one does. Everything else on this endpoint is a one-time payment event.
     */
    private static final Set<String> RECURRING_EVENT_TYPES = new Set<String>{
        'checkout.session.completed',
        'customer.subscription.created',
        'invoice.paid',
        'invoice.payment_failed',
        'customer.subscription.deleted'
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

        Gateway_Connection__c gateway;
        try {
            gateway = PayForceGatewayService.resolveActiveGateway(merchantId);
        } catch (Exception e) {
            reply(res, 404, 'That merchant has no active gateway connection.');
            return;
        }

        Map<String, Object> event = PayForceStripeAdapter.fetchEvent(
            gateway.Named_Credential_API_Name__c, claimedEventId
        );
        if (event == null) {
            reply(res, 401, 'Stripe does not recognise that event.');
            return;
        }

        /*
         * Nothing is written here, because nothing can be. This runs as the site Guest User, which
         * cannot see Webhook_Event__c at all and can never be granted Edit on Payment__c or
         * Recurring_Payment__c. Stripe's answer is boiled down to what it means and published onto
         * whichever platform event its own handler subscribes to; that handler records it and moves
         * the record as the Automated Process user. Deduplication lives there too, since the ledger
         * it checks is one the guest cannot read.
         */
        String stripeType = str(event.get('type'));
        Database.SaveResult published = RECURRING_EVENT_TYPES.contains(stripeType)
            ? publishRecurring(merchantId, claimedEventId, stripeType, event)
            : publishOneTime(merchantId, claimedEventId, stripeType, event);
        if (!published.isSuccess()) {
            // The one case where a retry helps: the event is real and was not handed on.
            reply(res, 500, 'The event could not be queued.');
            return;
        }
        reply(res, 200, 'ok');
    }

    private static Database.SaveResult publishOneTime(
        Id merchantId, String claimedEventId, String stripeType, Map<String, Object> event
    ) {
        Map<String, Object> eventObject = objectOf(event);
        return EventBus.publish(new PayForce_Webhook__e(
            Merchant_Id__c = merchantId,
            Event_Id__c = truncate(claimedEventId, EVENT_ID_MAX),
            Event_Type__c = mapType(stripeType),
            Intent_Id__c = (eventObject == null) ? null : truncate(intentIdFrom(eventObject), EVENT_ID_MAX),
            Payment_Status__c = (eventObject == null) ? null : statusFor(stripeType, eventObject),
            Payload__c = truncate(JSON.serialize(event), PAYLOAD_MAX)
        ));
    }

    /** Event_Type__c carries Stripe's own raw type here, not the Event_Type__c picklist mapping
     *  above - PayForceRecurringWebhookEventHandler.apply switches on the raw string. */
    private static Database.SaveResult publishRecurring(
        Id merchantId, String claimedEventId, String stripeType, Map<String, Object> event
    ) {
        return EventBus.publish(new PayForce_Recurring_Webhook__e(
            Merchant_Id__c = merchantId,
            Event_Id__c = truncate(claimedEventId, EVENT_ID_MAX),
            Event_Type__c = stripeType,
            Payload__c = truncate(JSON.serialize(event), PAYLOAD_MAX)
        ));
    }

    // ------------------------------------------------------------------ effects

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