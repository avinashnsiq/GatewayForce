/**
 * The endpoint Stripe posts subscription/billing events to.
 *
 * URL: /services/apexrest/gatewayforce/webhook/stripe/subscription/<merchantId>
 *
 * WHY THIS DOES NOT VERIFY A Stripe-Signature HEADER
 *   The obvious design for a Stripe webhook is HMAC-SHA256 over the raw body against a signing
 *   secret. GatewayForce cannot do that and still keep the secret out of reach of Apex: every secret
 *   this org stores for a gateway - see PayForceCredentialService - lives in the platform's encrypted
 *   External Credential store, which by design returns null for every encrypted parameter when read
 *   back. There is no way to compute an HMAC without first weakening where the secret lives, and this
 *   app does not do that for its existing Stripe webhook either (PayForceWebhookResource) or here.
 *
 *   The trust model already established by PayForceWebhookResource is used instead, unchanged: the
 *   posted body is a rumour, never a fact. It supplies an event id and nothing else is read from it.
 *   The handler then asks Stripe directly what that event says - PayForceStripeAdapter.fetchEvent,
 *   the same call PayForceWebhookResource already makes - using the merchant's own secret key out of
 *   the Named Credential, and acts solely on Stripe's answer. A forged body names an id Stripe has
 *   never heard of and is dropped. Every event this endpoint accepts is also recorded against a
 *   shared Webhook_Event__c ledger keyed on the Stripe event id, exactly like the existing webhook,
 *   so a subscription event and a payment event can never collide and a redelivery is recognised and
 *   answered 200 without being processed twice.
 *
 * WHY IT ALWAYS ANSWERS 200 ONCE THE EVENT IS REAL
 *   Stripe retries on anything but a 2xx. If GatewayForce's own processing is what broke, retrying
 *   would break the same way, so the failure is written to Processing_Error__c for a human and the
 *   delivery is still acknowledged. Only an unverifiable or malformed request gets a 4xx.
 *
 * A NOTE ON WHAT THIS CLASS DOES NOT DO
 *   Making this URL reachable from the open internet - a Salesforce Site with a Guest User scoped
 *   only to this Apex class, or an equivalent integration-user-authenticated relay - is a security
 *   review-worthy piece of org configuration and is deliberately left to a human. See the
 *   implementation report for exactly what is still needed before Stripe can reach this endpoint.
 */
@RestResource(urlMapping='/gatewayforce/webhook/stripe/subscription/*')
global without sharing class PayForceRecurringWebhookController {

    /*
     * without sharing is load bearing, matching PayForceWebhookResource: Stripe posts as the site
     * guest user, which owns nothing and can see nothing through sharing. Authorisation here is not
     * the running user, it is the callback to Stripe: nothing is written until Stripe itself confirms
     * the event.
     */

    private static final Integer PAYLOAD_MAX = 131072; // Webhook_Event__c.Raw_Payload__c
    private static final Integer ERROR_MAX = 32768; // Webhook_Event__c.Processing_Error__c
    private static final Integer EVENT_ID_MAX = 255; // Webhook_Event__c.External_Event_Id__c

    /** Every event this endpoint understands is filed under Other on the shared Event_Type__c picklist -
     *  see PayForceWebhookResource.EVENT_TYPE, which has no billing-shaped values of its own. Which
     *  Stripe event actually occurred is still fully recoverable from Raw_Payload__c. */
    private static final String EVENT_TYPE_OTHER = 'Other';

    private static final String RECURRING_STATUS_ACTIVE = 'Active';
    private static final String RECURRING_STATUS_PAST_DUE = 'Past Due';
    private static final String RECURRING_STATUS_CANCELLED = 'Cancelled';

    // Matches the value every other Captured payment in the system uses - see
    // PayForceCashPaymentService and PayForceCheckoutController.persistOutcome.
    private static final String PAYMENT_STATUS_CAPTURED = 'Captured';
    private static final String PAYMENT_TYPE_RECURRING = 'Recurring';
    // Deployed Payment__c.Capture_Type__c / Initiation_Channel__c values - see PayForceCashPaymentService
    // and PayForceCheckoutController, which use these same two literals.
    private static final String CAPTURE_TYPE_AUTO = 'Auto';
    private static final String INITIATION_CHANNEL_PAYMENT_LINK = 'Payment Link';

    private static final Integer TRANSACTION_TOKEN_MAX = 255; // Payment__c.Gateway_Transaction_Token__c

    /** Currencies Stripe bills in whole units - mirrors PayForceStripeAdapter.ZERO_DECIMAL. */
    private static final Set<String> ZERO_DECIMAL = new Set<String>{
        'BIF', 'CLP', 'DJF', 'GNF', 'JPY', 'KMF', 'KRW', 'MGA',
        'PYG', 'RWF', 'UGX', 'VND', 'VUV', 'XAF', 'XOF', 'XPF'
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

        // Cheap and before the callout, and shared with PayForceWebhookResource's own ledger: a
        // retry, and a redelivery of an event this org has already seen through either endpoint,
        // never reaches Stripe twice.
        List<Webhook_Event__c> seen = [
            SELECT Id FROM Webhook_Event__c WHERE External_Event_Id__c = :claimedEventId LIMIT 1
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
            Event_Type__c = EVENT_TYPE_OTHER,
            Raw_Payload__c = truncate(JSON.serialize(event), PAYLOAD_MAX),
            Received_Date__c = System.now(),
            // Verified against Stripe rather than against a signature - see the class header.
            Signature_Valid__c = true,
            Processing_Status__c = 'Received'
        );

        try {
            apply(event, gateway, row);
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
     * Routes on the verified event's own `type`. Recognised types are handled below; anything else
     * is acknowledged and left alone - see the class header on why an unrecognised type is not a
     * failure.
     */
    private static void apply(Map<String, Object> event, Gateway_Connection__c gateway, Webhook_Event__c row) {
        Map<String, Object> eventObject = objectOf(event);
        if (eventObject == null) {
            return;
        }

        String type = str(event.get('type'));
        if (type == 'checkout.session.completed') {
            applyCheckoutCompleted(eventObject, gateway);
        } else if (type == 'invoice.paid') {
            applyInvoicePaid(eventObject, row);
        } else if (type == 'invoice.payment_failed') {
            applyPaymentFailed(eventObject);
        } else if (type == 'customer.subscription.deleted') {
            applySubscriptionDeleted(eventObject);
        }
    }

    /**
     * A subscription Checkout Session finished. Looked up by the session id PayForceRecurringPaymentService
     * stamped on Recurring_Payment__c.Stripe_Checkout_Session_Id__c when the session was created -
     * never by anything in checkout.session.completed's own metadata, so a forged metadata block on
     * a real-but-unrelated event id could not redirect this write to a record it does not belong to.
     */
    private static void applyCheckoutCompleted(Map<String, Object> session, Gateway_Connection__c gateway) {
        String sessionId = str(session.get('id'));
        String subscriptionId = str(session.get('subscription'));
        String customerId = str(session.get('customer'));
        if (String.isBlank(sessionId) || String.isBlank(subscriptionId)) {
            return;
        }

        List<Recurring_Payment__c> found = [
            SELECT Id
            FROM Recurring_Payment__c
            WHERE Stripe_Checkout_Session_Id__c = :sessionId
            LIMIT 1
        ];
        if (found.isEmpty()) {
            return;
        }

        Recurring_Payment__c recurring = new Recurring_Payment__c(
            Id = found[0].Id,
            Status__c = RECURRING_STATUS_ACTIVE,
            Stripe_Subscription_Id__c = subscriptionId,
            Stripe_Customer_Id__c = customerId,
            Start_Date__c = Date.today()
        );

        // The Session object does not itself carry the billing period, so the freshly-created
        // Subscription is read back for it. A failure here still leaves the subscription Active with
        // its Stripe id recorded - the next invoice.paid corrects the billing date regardless.
        PayForceStripeSubscriptionAdapter.SubscriptionResult sub =
            PayForceStripeSubscriptionAdapter.retrieveSubscription(gateway.Named_Credential_API_Name__c, subscriptionId);
        if (sub.success && sub.currentPeriodEnd != null) {
            recurring.Next_Billing_Date__c = sub.currentPeriodEnd.date();
        }
        update recurring;

        spendLinkFor(sessionId);
    }

    /**
     * Marks the Payment_Link__c the payer used as spent, once Stripe confirms the subscription
     * actually started.
     *
     * WHY THE LINK AND NOT JUST THE SUBSCRIPTION
     *   Moving Recurring_Payment__c to Active above used to be the whole guard: getRecurringCheckoutUrl
     *   refused to hand back the Checkout URL for anything that was no longer Pending Setup. A
     *   Community payer cannot see Recurring_Payment__c - nothing shares it to a Customer Community
     *   licence - so that method now reads Payment_Link__c instead, and the guard has to live where
     *   the payer can see it. Spending the link puts it there, in the field
     *   PayForceCheckoutController.invalidReasonFor already checks: a second visit is refused with
     *   "This payment link has already been used" before the pay button is ever rendered.
     *
     *   Swallowed on failure, deliberately. The subscription is live and recorded by this point; a
     *   link left unspent is a stale button, not a lost payment, and throwing here would fail the
     *   whole webhook and have Stripe redeliver an event that has already been applied.
     */
    private static void spendLinkFor(String sessionId) {
        try {
            List<Payment_Link__c> links = [
                SELECT Id, Use_Count__c, Max_Allowed_Uses__c
                FROM Payment_Link__c
                WHERE Link_Token__c = :sessionId
                LIMIT 1
            ];
            if (links.isEmpty()) {
                return;
            }
            Decimal allowed = (links[0].Max_Allowed_Uses__c == null) ? 1 : links[0].Max_Allowed_Uses__c;
            update new Payment_Link__c(Id = links[0].Id, Use_Count__c = allowed);
        } catch (Exception e) {
            System.debug(
                LoggingLevel.ERROR,
                'PayForceRecurringWebhookController.spendLinkFor could not spend the link - ' +
                    e.getTypeName() + ': ' + e.getMessage()
            );
        }
    }

    /**
     * A billing cycle was charged. Looked up by the subscription id Stripe itself put on the invoice,
     * matched against Stripe_Subscription_Id__c.
     *
     * IDEMPOTENCY, TWICE OVER
     *   The Webhook_Event__c ledger above already stops a redelivered event from reaching this method
     *   a second time, but invoice.paid also fires for the invoice that Checkout itself settles, and
     *   could in principle be redelivered under a different Stripe event id for the same invoice. The
     *   external-id uniqueness on Payment__c.Stripe_Invoice_Id__c is the second, storage-level guard:
     *   a duplicate insert loses the unique-index race and is caught rather than propagated.
     */
    private static void applyInvoicePaid(Map<String, Object> invoice, Webhook_Event__c row) {
        String subscriptionId = str(invoice.get('subscription'));
        String invoiceId = str(invoice.get('id'));
        if (String.isBlank(subscriptionId) || String.isBlank(invoiceId)) {
            return;
        }

        List<Payment__c> alreadyRecorded = [
            SELECT Id FROM Payment__c WHERE Stripe_Invoice_Id__c = :invoiceId LIMIT 1
        ];
        if (!alreadyRecorded.isEmpty()) {
            return;
        }

        List<Recurring_Payment__c> found = [
            SELECT Id, Merchant__c, Amount__c, Currency__c
            FROM Recurring_Payment__c
            WHERE Stripe_Subscription_Id__c = :subscriptionId
            LIMIT 1
        ];
        if (found.isEmpty()) {
            return;
        }
        Recurring_Payment__c recurring = found[0];

        Decimal amount = amountPaidOf(invoice, recurring);

        Payment__c payment = new Payment__c(
            Merchant__c = recurring.Merchant__c,
            Recurring_Payment__c = recurring.Id,
            Amount__c = amount,
            Currency__c = recurring.Currency__c,
            Status__c = PAYMENT_STATUS_CAPTURED,
            Payment_Type__c = PAYMENT_TYPE_RECURRING,
            // Auto, not Manual: Stripe has already taken the money by the time invoice.paid fires -
            // there is no separate capture step for GatewayForce to perform, exactly the reasoning
            // PayForceCashPaymentService uses for its own Auto-captured payments.
            Capture_Type__c = CAPTURE_TYPE_AUTO,
            // The closest deployed Initiation_Channel__c value: every subscription starts from the
            // Stripe Checkout link PayForceRecurringPaymentService emails out, and each later cycle
            // is Stripe auto-billing off the instrument authorised through that same link.
            Initiation_Channel__c = INITIATION_CHANNEL_PAYMENT_LINK,
            Processed_Date__c = System.now(),
            Stripe_Invoice_Id__c = invoiceId,
            Gateway_Transaction_Token__c = truncate(subscriptionId, TRANSACTION_TOKEN_MAX)
        );

        try {
            insert payment;
        } catch (DmlException e) {
            // Lost a race with another delivery of an equivalent invoice - it already recorded this
            // cycle, so there is nothing left for this one to do.
            return;
        }
        row.Payment__c = payment.Id;

        Recurring_Payment__c toUpdate = new Recurring_Payment__c(Id = recurring.Id, Status__c = RECURRING_STATUS_ACTIVE);
        Object periodEnd = invoice.get('period_end');
        if (periodEnd != null) {
            toUpdate.Next_Billing_Date__c = Datetime.newInstance(Long.valueOf(String.valueOf(periodEnd)) * 1000).date();
        }
        update toUpdate;
    }

    /** A scheduled charge failed. The subscription is left as Stripe left it - still open to retry. */
    private static void applyPaymentFailed(Map<String, Object> invoice) {
        String subscriptionId = str(invoice.get('subscription'));
        if (String.isBlank(subscriptionId)) {
            return;
        }
        List<Recurring_Payment__c> found = [
            SELECT Id FROM Recurring_Payment__c WHERE Stripe_Subscription_Id__c = :subscriptionId LIMIT 1
        ];
        if (found.isEmpty()) {
            return;
        }
        update new Recurring_Payment__c(Id = found[0].Id, Status__c = RECURRING_STATUS_PAST_DUE);
    }

    /** Stripe itself ended the subscription - exhausted retries, or cancelled from the Stripe dashboard. */
    private static void applySubscriptionDeleted(Map<String, Object> subscription) {
        String subscriptionId = str(subscription.get('id'));
        if (String.isBlank(subscriptionId)) {
            return;
        }
        List<Recurring_Payment__c> found = [
            SELECT Id FROM Recurring_Payment__c WHERE Stripe_Subscription_Id__c = :subscriptionId LIMIT 1
        ];
        if (found.isEmpty()) {
            return;
        }
        update new Recurring_Payment__c(
            Id = found[0].Id, Status__c = RECURRING_STATUS_CANCELLED, Cancelled_Date__c = Date.today()
        );
    }

    // ------------------------------------------------------------------ money

    /** The invoice's own amount_paid when Stripe sent one, in the currency's major unit; otherwise the standing amount. */
    private static Decimal amountPaidOf(Map<String, Object> invoice, Recurring_Payment__c recurring) {
        Object raw = invoice.get('amount_paid');
        if (raw == null) {
            return recurring.Amount__c;
        }
        Long minor;
        try {
            minor = Long.valueOf(String.valueOf(raw));
        } catch (Exception e) {
            return recurring.Amount__c;
        }
        String code = String.isBlank(recurring.Currency__c) ? 'USD' : recurring.Currency__c.toUpperCase();
        if (ZERO_DECIMAL.contains(code)) {
            return Decimal.valueOf(minor);
        }
        return Decimal.valueOf(minor).divide(100, 2, System.RoundingMode.HALF_UP);
    }

    // ------------------------------------------------------------------ payload reading
    // Identical in shape to PayForceWebhookResource's own helpers, duplicated rather than shared so
    // neither webhook depends on the other's private surface.

    private static String suffixOf(RestRequest req) {
        String uri = (req == null || req.requestURI == null) ? '' : req.requestURI;
        Integer cut = uri.lastIndexOf('/');
        return (cut < 0 || cut == uri.length() - 1) ? null : uri.substring(cut + 1);
    }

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
