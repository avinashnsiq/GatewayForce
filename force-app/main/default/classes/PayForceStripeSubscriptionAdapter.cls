/**
 * Speaks Stripe Billing.
 *
 * PayForceStripeAdapter owns one-off PaymentIntents and one-off hosted Checkout Sessions. A
 * subscription is a different Stripe object family end to end - Checkout Sessions in `mode=subscription`,
 * Subscription objects, recurring Prices built inline rather than pre-created - so it gets its own
 * adapter rather than growing extra branches through the one-off methods above. The shape handed back
 * to callers still follows the same convention: a small wrapper class per operation, never the raw
 * Stripe payload.
 *
 * No key is handled here, same as PayForceStripeAdapter. Every request goes to callout:<NamedCredential>,
 * and the Named Credential merges the secret key into the Authorization header from the encrypted
 * credential store.
 */
public with sharing class PayForceStripeSubscriptionAdapter {

    private static final String CALLOUT_PREFIX = 'callout:';
    private static final String PATH_SESSIONS = '/v1/checkout/sessions';
    private static final String PATH_SUBSCRIPTIONS = '/v1/subscriptions/';
    private static final String PATH_SUBSCRIPTIONS_CREATE = '/v1/subscriptions';
    private static final String PATH_SETUP_INTENTS = '/v1/setup_intents';
    private static final String PATH_PRODUCTS = '/v1/products';
    private static final String PATH_INVOICE_ITEMS = '/v1/invoiceitems';
    private static final String PATH_INVOICES = '/v1/invoices';
    private static final Integer TIMEOUT_MS = 60000;
    private static final String FORM_CONTENT_TYPE = 'application/x-www-form-urlencoded;charset=UTF-8';

    /** Mirrors PayForceStripeAdapter.ZERO_DECIMAL - currencies Stripe bills in whole units. */
    private static final Set<String> ZERO_DECIMAL = new Set<String>{
        'BIF', 'CLP', 'DJF', 'GNF', 'JPY', 'KMF', 'KRW', 'MGA',
        'PYG', 'RWF', 'UGX', 'VND', 'VUV', 'XAF', 'XOF', 'XPF'
    };

    /**
     * Frequency__c value -> the recurring[interval] / recurring[interval_count] pair Stripe expects.
     * Half-Yearly has no native Stripe interval, so it travels as six one-month intervals - the
     * documented way to bill every N periods rather than every one.
     */
    private static final Map<String, String> INTERVAL_BY_FREQUENCY = new Map<String, String>{
        'Monthly' => 'month',
        'Half-Yearly' => 'month',
        'Yearly' => 'year'
    };
    private static final Map<String, String> INTERVAL_COUNT_BY_FREQUENCY = new Map<String, String>{
        'Monthly' => '1',
        'Half-Yearly' => '6',
        'Yearly' => '1'
    };

    // ------------------------------------------------------------------ wrappers

    /** What creating a subscription Checkout Session tells us. */
    public class SubscriptionSessionResult {
        @AuraEnabled public Boolean success = false;
        @AuraEnabled public String sessionId;
        @AuraEnabled public String url;
        @AuraEnabled public String errorMessage;
    }

    /** What Stripe reports about a Subscription object - read after Checkout completes, or on cancel. */
    public class SubscriptionResult {
        @AuraEnabled public Boolean success = false;
        @AuraEnabled public String subscriptionId;
        @AuraEnabled public String customerId;
        @AuraEnabled public String status;
        @AuraEnabled public Datetime currentPeriodEnd;
        /**
         * The subscription's own first item price, in Stripe's own minor units and currency - read
         * back so chargeFullCycleNow can bill a one-off invoice item at the exact price the payer is
         * actually on. Read as a raw amount rather than carrying the Price id forward and letting a
         * later call re-resolve it, because a Price already in use in this org has been seen to come
         * back `active: false` (superseded by a later plan-change) - still valid for the subscription
         * that is already on it, but not guaranteed usable to mint a brand new Invoice Item against.
         */
        @AuraEnabled public Long priceUnitAmount;
        @AuraEnabled public String priceCurrency;
        @AuraEnabled public String errorMessage;
    }

    /**
     * What reading the Checkout Session back tells the on-page setup flow - not to complete it, but
     * as the one place that still knows this subscription's amount, currency and billing interval.
     * See retrieveCheckoutSession's own header for why nothing here duplicates them into a new field.
     */
    public class CheckoutSessionResult {
        @AuraEnabled public Boolean success = false;
        @AuraEnabled public String sessionId;
        @AuraEnabled public Decimal amount;
        @AuraEnabled public String currencyCode;
        @AuraEnabled public String frequency;
        @AuraEnabled public String customerEmail;
        @AuraEnabled public String errorMessage;
    }

    /** What chargeFullCycleNow's one-off invoice tells the caller - see that method's own header. */
    public class InvoiceChargeResult {
        @AuraEnabled public Boolean success = false;
        @AuraEnabled public String invoiceId;
        @AuraEnabled public Decimal amount;
        @AuraEnabled public String currencyCode;
        @AuraEnabled public String status;
        @AuraEnabled public String errorMessage;
    }

    /** What creating a SetupIntent tells us - just enough for the page to confirm it with Stripe.js. */
    public class SetupIntentResult {
        @AuraEnabled public Boolean success = false;
        @AuraEnabled public String clientSecret;
        @AuraEnabled public String setupIntentId;
        @AuraEnabled public String errorMessage;
    }

    /**
     * What creating a Subscription tells the caller - either it is live, or Stripe still needs an
     * authentication step for the FIRST charge specifically. See createSubscription's own header.
     */
    public class SubscriptionCreateResult {
        @AuraEnabled public Boolean success = false;
        @AuraEnabled public String subscriptionId;
        @AuraEnabled public String customerId;
        @AuraEnabled public String status;
        @AuraEnabled public String paymentIntentStatus;
        @AuraEnabled public String paymentIntentClientSecret;
        @AuraEnabled public String errorMessage;
    }

    // ------------------------------------------------------------------ checkout session

    /**
     * Opens a Stripe-hosted Checkout Session in subscription mode and returns the URL to send the
     * payer to.
     *
     * Pricing is built inline with line_items[0][price_data][recurring][...] rather than referencing
     * a pre-created Stripe Price, exactly as PayForceStripeAdapter.createCheckoutSession builds an
     * ad-hoc one-off price - GatewayForce amounts are set per Payment Request, not modelled as a
     * catalogue of Stripe Prices.
     *
     * @param frequency          Recurring_Payment__c.Frequency__c - Monthly, Half-Yearly or Yearly.
     * @param recurringPaymentId echoed back in Stripe's metadata so the subscription webhook can
     *                           correlate a checkout.session.completed event to this record without
     *                           trusting anything the payer's browser sends back.
     */
    public static SubscriptionSessionResult createCheckoutSession(
        String namedCredential, Decimal amount, String currencyCode, String frequency, String description,
        String successUrl, String cancelUrl, String customerEmail, Id recurringPaymentId, Id paymentRequestId
    ) {
        SubscriptionSessionResult out = new SubscriptionSessionResult();

        String interval = INTERVAL_BY_FREQUENCY.get(frequency);
        String intervalCount = INTERVAL_COUNT_BY_FREQUENCY.get(frequency);
        if (interval == null || intervalCount == null) {
            out.errorMessage = 'Unrecognised billing frequency: ' + frequency + '.';
            return out;
        }

        Map<String, String> form = new Map<String, String>{
            'mode' => 'subscription',
            'success_url' => successUrl,
            'cancel_url' => cancelUrl,
            'line_items[0][quantity]' => '1',
            'line_items[0][price_data][currency]' => currencyCode.toLowerCase(),
            'line_items[0][price_data][unit_amount]' => String.valueOf(minorUnits(amount, currencyCode)),
            'line_items[0][price_data][recurring][interval]' => interval,
            'line_items[0][price_data][recurring][interval_count]' => intervalCount,
            'line_items[0][price_data][product_data][name]' =>
                String.isBlank(description) ? 'Recurring payment' : description,
            'metadata[recurring_payment_id]' => recurringPaymentId == null ? '' : String.valueOf(recurringPaymentId),
            'metadata[payment_request_id]' => paymentRequestId == null ? '' : String.valueOf(paymentRequestId)
        };
        if (String.isNotBlank(customerEmail)) {
            form.put('customer_email', customerEmail.trim());
        }

        HttpRequest request = new HttpRequest();
        request.setEndpoint(CALLOUT_PREFIX + namedCredential + PATH_SESSIONS);
        request.setMethod('POST');
        request.setHeader('Accept', 'application/json');
        request.setHeader('Content-Type', FORM_CONTENT_TYPE);
        // Scoped the same way PayForceStripeAdapter.createCheckoutSession scopes its key: to the
        // record this session is being raised for, so a retry replays rather than opening a second
        // subscription for the same Recurring_Payment__c.
        request.setHeader('Idempotency-Key', idempotencyKey(new List<String>{
            'subscription-session', String.valueOf(recurringPaymentId), currencyCode, String.valueOf(amount),
            frequency, successUrl, cancelUrl
        }));
        request.setTimeout(TIMEOUT_MS);
        request.setBody(encode(form));

        HttpResponse response;
        try {
            response = new Http().send(request);
        } catch (System.CalloutException e) {
            out.errorMessage = e.getMessage();
            return out;
        }

        Map<String, Object> body = parse(response.getBody());
        if (body != null && body.get('error') instanceof Map<String, Object>) {
            Map<String, Object> err = (Map<String, Object>) body.get('error');
            out.errorMessage = str(err.get('message'));
            return out;
        }
        if (response.getStatusCode() < 200 || response.getStatusCode() >= 300 || body == null) {
            out.errorMessage = String.isBlank(response.getBody())
                ? 'Stripe returned HTTP ' + response.getStatusCode() + ' with no response body.'
                : response.getBody();
            return out;
        }

        out.sessionId = str(body.get('id'));
        out.url = str(body.get('url'));
        out.success = String.isNotBlank(out.url);
        if (!out.success) {
            out.errorMessage = 'Stripe accepted the request but returned no checkout URL.';
        }
        return out;
    }

    // ------------------------------------------------------------------ on-page setup

    /**
     * Reads the Checkout Session createCheckoutSession already opened for this link, expanded to
     * the recurring Price built inline for it - not to complete the session, but because it is the
     * one place that still knows this subscription's amount, currency and billing interval.
     *
     * WHY THIS INSTEAD OF A NEW FIELD
     *   PayForceRecurringCheckoutController - the caller - never reads Recurring_Payment__c (see its
     *   own header for why: that object is not readable by a Customer Community licence under any
     *   sharing mode). Duplicating Frequency__c/Amount__c/Currency__c onto a Community-visible object
     *   just to read them back would be new schema in service of a value Stripe already has recorded
     *   correctly. A callout answers to a bearer secret key, not to Salesforce sharing, so reading it
     *   from Stripe directly needs none of that.
     *
     * expand[]=line_items.data.price is what puts the interval on the response at all - a session
     * built from inline price_data (see createCheckoutSession) has no pre-existing Price object to
     * look up any other way.
     */
    public static CheckoutSessionResult retrieveCheckoutSession(String namedCredential, String sessionId) {
        CheckoutSessionResult out = new CheckoutSessionResult();

        HttpRequest request = new HttpRequest();
        request.setEndpoint(
            CALLOUT_PREFIX + namedCredential + PATH_SESSIONS + '/' +
            EncodingUtil.urlEncode(sessionId, 'UTF-8') + '?expand[]=line_items.data.price'
        );
        request.setMethod('GET');
        request.setHeader('Accept', 'application/json');
        request.setTimeout(TIMEOUT_MS);

        HttpResponse response;
        try {
            response = new Http().send(request);
        } catch (System.CalloutException e) {
            out.errorMessage = e.getMessage();
            return out;
        }

        Map<String, Object> body = parse(response.getBody());
        if (body != null && body.get('error') instanceof Map<String, Object>) {
            out.errorMessage = str(((Map<String, Object>) body.get('error')).get('message'));
            return out;
        }
        if (response.getStatusCode() < 200 || response.getStatusCode() >= 300 || body == null) {
            out.errorMessage = String.isBlank(response.getBody())
                ? 'Stripe returned HTTP ' + response.getStatusCode() + ' with no response body.'
                : response.getBody();
            return out;
        }

        out.sessionId = str(body.get('id'));
        out.currencyCode = str(body.get('currency'));
        Object amountTotal = body.get('amount_total');
        out.amount = (amountTotal == null) ? null : majorUnits(Long.valueOf(String.valueOf(amountTotal)), out.currencyCode);
        out.customerEmail = str(body.get('customer_email'));

        Map<String, Object> recurring = recurringPriceOf(body);
        if (recurring != null) {
            out.frequency = frequencyFor(str(recurring.get('interval')), str(recurring.get('interval_count')));
        }

        out.success = String.isNotBlank(out.sessionId);
        if (!out.success) {
            out.errorMessage = 'Stripe does not recognise that checkout session.';
        }
        return out;
    }

    /** Digs line_items.data[0].price.recurring out of an expanded Checkout Session response. */
    private static Map<String, Object> recurringPriceOf(Map<String, Object> session) {
        Object lineItems = session.get('line_items');
        if (!(lineItems instanceof Map<String, Object>)) {
            return null;
        }
        Object data = ((Map<String, Object>) lineItems).get('data');
        if (!(data instanceof List<Object>) || ((List<Object>) data).isEmpty()) {
            return null;
        }
        Object first = ((List<Object>) data)[0];
        if (!(first instanceof Map<String, Object>)) {
            return null;
        }
        Object price = ((Map<String, Object>) first).get('price');
        if (!(price instanceof Map<String, Object>)) {
            return null;
        }
        Object recurring = ((Map<String, Object>) price).get('recurring');
        return (recurring instanceof Map<String, Object>) ? (Map<String, Object>) recurring : null;
    }

    /**
     * The reverse of INTERVAL_BY_FREQUENCY/INTERVAL_COUNT_BY_FREQUENCY - Stripe's pair back to ours.
     *
     * intervalCount is read through a Decimal, not compared as the raw string str() produced: Stripe
     * sends it as an unquoted JSON number, which JSON.deserializeUntyped always turns into a Double -
     * "6.0", not "6" - so a direct string compare against INTERVAL_COUNT_BY_FREQUENCY's "6" would
     * never match and this would silently return null for every session.
     */
    private static String frequencyFor(String interval, String intervalCount) {
        Integer count = parseIntervalCount(intervalCount);
        if (interval == null || count == null) {
            return null;
        }
        for (String frequency : INTERVAL_BY_FREQUENCY.keySet()) {
            if (INTERVAL_BY_FREQUENCY.get(frequency).equals(interval)
                    && INTERVAL_COUNT_BY_FREQUENCY.get(frequency).equals(String.valueOf(count))) {
                return frequency;
            }
        }
        return null;
    }

    private static Integer parseIntervalCount(String raw) {
        if (String.isBlank(raw)) {
            return null;
        }
        try {
            return Decimal.valueOf(raw).intValue();
        } catch (Exception e) {
            return null;
        }
    }

    /**
     * Opens a SetupIntent scoped for future off-session use - the on-page equivalent of the card
     * step inside createCheckoutSession, so a subscription's first billing instrument can be
     * collected with Stripe.js in this page's own layout instead of being sent to Stripe's hosted
     * Checkout page. usage=off_session is what tells Stripe every later renewal will charge this
     * instrument with nobody at the browser, the same flag PayForceStripeAdapter.chargeOffSession
     * relies on for EMI Auto Pay.
     */
    public static SetupIntentResult createSetupIntent(String namedCredential, String customerId) {
        SetupIntentResult out = new SetupIntentResult();

        Map<String, String> form = new Map<String, String>{
            'customer' => customerId,
            'usage' => 'off_session',
            'automatic_payment_methods[enabled]' => 'true'
        };

        HttpRequest request = new HttpRequest();
        request.setEndpoint(CALLOUT_PREFIX + namedCredential + PATH_SETUP_INTENTS);
        request.setMethod('POST');
        request.setHeader('Accept', 'application/json');
        request.setHeader('Content-Type', FORM_CONTENT_TYPE);
        // Scoped to the customer alone, deliberately: a retried "Pay securely" click for the same
        // payer reuses the same SetupIntent rather than opening a second one behind their back.
        request.setHeader('Idempotency-Key', idempotencyKey(new List<String>{ 'setup-intent', customerId }));
        request.setTimeout(TIMEOUT_MS);
        request.setBody(encode(form));

        HttpResponse response;
        try {
            response = new Http().send(request);
        } catch (System.CalloutException e) {
            out.errorMessage = e.getMessage();
            return out;
        }

        Map<String, Object> body = parse(response.getBody());
        if (body != null && body.get('error') instanceof Map<String, Object>) {
            out.errorMessage = str(((Map<String, Object>) body.get('error')).get('message'));
            return out;
        }
        if (response.getStatusCode() < 200 || response.getStatusCode() >= 300 || body == null) {
            out.errorMessage = String.isBlank(response.getBody())
                ? 'Stripe returned HTTP ' + response.getStatusCode() + ' with no response body.'
                : response.getBody();
            return out;
        }

        out.setupIntentId = str(body.get('id'));
        out.clientSecret = str(body.get('client_secret'));
        out.success = String.isNotBlank(out.clientSecret);
        if (!out.success) {
            out.errorMessage = 'Stripe created the setup but returned nothing for the page to confirm.';
        }
        return out;
    }

    /** What creating the ad-hoc Product tells createSubscription - an id to bill against, or why not. */
    private class ProductResult {
        String productId;
        String errorMessage;
    }

    /**
     * Mints a Stripe Product to bill against - one per subscription, matching the ad-hoc-pricing
     * philosophy this class already uses elsewhere (see createCheckoutSession's own header):
     * GatewayForce amounts are set per Payment Request, not modelled as a reusable catalogue.
     * Never throws; a failure comes back as errorMessage, always Stripe's own wording rather than a
     * generic placeholder - the one other time this swallowed the real reason (an idempotency
     * conflict, as it happens) cost a live debugging round trip to uncover from the outside.
     *
     * IDEMPOTENT PER LINK, NOT LEFT TO MINT A NEW PRODUCT EVERY CALL
     *   Without an Idempotency-Key here, a retried "Pay securely" click for the same link would
     *   mint a SECOND product with a different id, and createSubscription's own Idempotency-Key
     *   (scoped to the same link) would then be replayed against a request body that genuinely
     *   differs from the first attempt's - Stripe refuses that outright ("Keys for idempotent
     *   requests can only be used with the same parameters they were first used with"), rather
     *   than returning either attempt's result. Scoping this call to the same link keeps every
     *   retry minting - or replaying - the identical product, so createSubscription's own key
     *   always sees the same request body too. The name is never expected to vary between two
     *   attempts for the same link in production - confirmRecurringSetup always passes null through
     *   to the same 'Recurring payment' default - so this key does not also need to fold the name
     *   in; the "v3" tag below exists only because earlier manual testing against one real link used
     *   several different names against this same key while debugging the two issues above it.
     */
    private static ProductResult createProduct(String namedCredential, String name, String idempotencyScope) {
        ProductResult out = new ProductResult();

        HttpRequest request = new HttpRequest();
        request.setEndpoint(CALLOUT_PREFIX + namedCredential + PATH_PRODUCTS);
        request.setMethod('POST');
        request.setHeader('Accept', 'application/json');
        request.setHeader('Content-Type', FORM_CONTENT_TYPE);
        request.setHeader('Idempotency-Key', idempotencyKey(new List<String>{ 'subscription-product-v3', idempotencyScope }));
        request.setTimeout(TIMEOUT_MS);
        request.setBody(encode(new Map<String, String>{ 'name' => name }));

        HttpResponse response;
        try {
            response = new Http().send(request);
        } catch (System.CalloutException e) {
            out.errorMessage = e.getMessage();
            return out;
        }

        Map<String, Object> body = parse(response.getBody());
        if (body != null && body.get('error') instanceof Map<String, Object>) {
            out.errorMessage = str(((Map<String, Object>) body.get('error')).get('message'));
            return out;
        }
        if (response.getStatusCode() < 200 || response.getStatusCode() >= 300 || body == null) {
            out.errorMessage = String.isBlank(response.getBody())
                ? 'Stripe returned HTTP ' + response.getStatusCode() + ' with no response body.'
                : response.getBody();
            return out;
        }

        out.productId = str(body.get('id'));
        if (String.isBlank(out.productId)) {
            out.errorMessage = 'Stripe accepted the request but returned no product id.';
        }
        return out;
    }

    /**
     * Creates the Subscription itself once a payment method has been collected on-page via
     * createSetupIntent - the raw-API sibling of createCheckoutSession, for a payer who never
     * leaves GatewayForce's own page.
     *
     * payment_behavior=default_incomplete leaves the subscription (and its first invoice) at
     * status=incomplete until a payment is actually confirmed - Stripe never attempts the first
     * charge synchronously during this call, in this account's current API version. The caller is
     * always expected to confirm it client-side, exactly once, with the client secret this method
     * returns - not only when a card needs its own authentication step, unlike an older API version
     * where Stripe would attempt the charge here and only hand back a client secret if that attempt
     * came back requires_action. confirmCardSetup already handled setup-time authentication; this is
     * the separate, now-always-required confirmation of the first charge itself.
     *
     * WHERE THE CLIENT SECRET ACTUALLY LIVES NOW
     *   expand[]=latest_invoice.payment_intent - Stripe's older, once-documented shape - comes back
     *   empty on this account: the invoice carries no payment_intent at all until one is confirmed
     *   into existence. Current Stripe accounts expose it instead at
     *   latest_invoice.confirmation_secret.client_secret (confirmation_secret.type says what kind of
     *   secret it is - "payment_intent" here), which is the value Stripe's own current subscriptions
     *   guide documents returning to the front end. It is the same kind of client secret
     *   stripe.confirmCardPayment already takes, not a different call. Both expands are requested and
     *   both shapes are read, so this keeps working if this account's API version ever changes back.
     *
     * metadata carries the Payment_Link__c token, not a Salesforce record Id - see
     * PayForceRecurringCheckoutController's header on why: nothing in that call chain has one to
     * give. PayForceRecurringWebhookEventHandler.applySubscriptionCreated reads it back to correlate.
     */
    public static SubscriptionCreateResult createSubscription(
        String namedCredential, String customerId, String paymentMethodId,
        Decimal amount, String currencyCode, String frequency, String description, String linkToken
    ) {
        SubscriptionCreateResult out = new SubscriptionCreateResult();

        String interval = INTERVAL_BY_FREQUENCY.get(frequency);
        String intervalCount = INTERVAL_COUNT_BY_FREQUENCY.get(frequency);
        if (interval == null || intervalCount == null) {
            out.errorMessage = 'Unrecognised billing frequency: ' + frequency + '.';
            return out;
        }

        /*
         * Unlike createCheckoutSession's line_items[0][price_data][product_data][name] - which
         * Checkout Sessions accept as a way to build an ad-hoc product inline - POST /v1/subscriptions
         * has no product_data shorthand on its own price_data: Stripe answers "Received unknown
         * parameter: items[0][price_data][product_data]. Did you mean product?" and refuses the whole
         * request. A real Product has to be minted first and referenced by id instead.
         */
        ProductResult product = createProduct(
            namedCredential, String.isBlank(description) ? 'Recurring payment' : description, linkToken
        );
        if (String.isBlank(product.productId)) {
            out.errorMessage = String.isBlank(product.errorMessage) ? 'unknown error.' : product.errorMessage;
            return out;
        }
        String productId = product.productId;

        Map<String, String> form = new Map<String, String>{
            'customer' => customerId,
            'default_payment_method' => paymentMethodId,
            'items[0][price_data][currency]' => currencyCode.toLowerCase(),
            'items[0][price_data][unit_amount]' => String.valueOf(minorUnits(amount, currencyCode)),
            'items[0][price_data][recurring][interval]' => interval,
            'items[0][price_data][recurring][interval_count]' => intervalCount,
            'items[0][price_data][product]' => productId,
            'payment_behavior' => 'default_incomplete',
            'expand[0]' => 'latest_invoice.confirmation_secret',
            'expand[1]' => 'latest_invoice.payment_intent',
            'metadata[payment_link_token]' => linkToken
        };

        HttpRequest request = new HttpRequest();
        request.setEndpoint(CALLOUT_PREFIX + namedCredential + PATH_SUBSCRIPTIONS_CREATE);
        request.setMethod('POST');
        request.setHeader('Accept', 'application/json');
        request.setHeader('Content-Type', FORM_CONTENT_TYPE);
        /*
         * Scoped to the link, not the payment method: a retried click for the same subscription
         * must reuse the same Subscription rather than opening a second standing charge - which is
         * exactly why createProduct above is idempotent per link too, and why this scope carries a
         * version tag. Without one, a link whose EARLIER attempt used a different request body -
         * before createProduct was made idempotent, or after any future change to this form - keeps
         * colliding with that stale key forever (Stripe caches an idempotency conflict same as a
         * success, with no expiry short of the standard 24 hours): every retry fails with "Keys for
         * idempotent requests can only be used with the same parameters they were first used with",
         * regardless of how correct the current code is. Bumping the tag here is how a shipped fix
         * to this form actually reaches links that were already attempted under the old one.
         */
        request.setHeader('Idempotency-Key', idempotencyKey(new List<String>{ 'subscription-create-v2', linkToken }));
        request.setTimeout(TIMEOUT_MS);
        request.setBody(encode(form));

        HttpResponse response;
        try {
            response = new Http().send(request);
        } catch (System.CalloutException e) {
            out.errorMessage = e.getMessage();
            return out;
        }

        Map<String, Object> body = parse(response.getBody());
        if (body != null && body.get('error') instanceof Map<String, Object>) {
            out.errorMessage = str(((Map<String, Object>) body.get('error')).get('message'));
            return out;
        }
        if (response.getStatusCode() < 200 || response.getStatusCode() >= 300 || body == null) {
            out.errorMessage = String.isBlank(response.getBody())
                ? 'Stripe returned HTTP ' + response.getStatusCode() + ' with no response body.'
                : response.getBody();
            return out;
        }

        out.subscriptionId = str(body.get('id'));
        out.customerId = str(body.get('customer'));
        out.status = str(body.get('status'));

        Object latestInvoice = body.get('latest_invoice');
        if (latestInvoice instanceof Map<String, Object>) {
            Map<String, Object> invoice = (Map<String, Object>) latestInvoice;

            // Current shape first - see the method header on why payment_intent alone came back empty.
            Object confirmationSecret = invoice.get('confirmation_secret');
            if (confirmationSecret instanceof Map<String, Object>) {
                out.paymentIntentClientSecret = str(((Map<String, Object>) confirmationSecret).get('client_secret'));
            }

            Object paymentIntent = invoice.get('payment_intent');
            if (paymentIntent instanceof Map<String, Object>) {
                out.paymentIntentStatus = str(((Map<String, Object>) paymentIntent).get('status'));
                if (String.isBlank(out.paymentIntentClientSecret)) {
                    out.paymentIntentClientSecret = str(((Map<String, Object>) paymentIntent).get('client_secret'));
                }
            }
        }

        /*
         * success is the rare case now - a subscription with nothing left to confirm (already active,
         * or on a trial). Everything else with a client secret to confirm is not a failure either: see
         * the method header on why the caller is always expected to confirm the first charge, not only
         * when a card needs its own authentication step.
         */
        out.success = 'active'.equals(out.status) || 'trialing'.equals(out.status)
            || 'succeeded'.equals(out.paymentIntentStatus);
        if (!out.success && String.isNotBlank(out.paymentIntentClientSecret)) {
            out.errorMessage = null;
        } else if (!out.success && String.isBlank(out.errorMessage)) {
            out.errorMessage = 'The subscription could not be started.';
        }
        return out;
    }

    /** The reverse of minorUnits - Stripe's smallest-unit amount back to a display Decimal. */
    private static Decimal majorUnits(Long minor, String currencyCode) {
        String code = String.isBlank(currencyCode) ? 'USD' : currencyCode.trim().toUpperCase();
        if (ZERO_DECIMAL.contains(code)) {
            return Decimal.valueOf(minor);
        }
        return Decimal.valueOf(minor).divide(100, 2, System.RoundingMode.HALF_UP);
    }

    // ------------------------------------------------------------------ retrieve

    /** Reads a Subscription straight from Stripe - GET /v1/subscriptions/{id}. */
    public static SubscriptionResult retrieveSubscription(String namedCredential, String subscriptionId) {
        return send(namedCredential, 'GET', PATH_SUBSCRIPTIONS + EncodingUtil.urlEncode(subscriptionId, 'UTF-8'), null);
    }

    // ------------------------------------------------------------------ cancel

    /**
     * Cancels a Subscription - DELETE /v1/subscriptions/{id}, which is the endpoint Stripe documents
     * for ending a subscription immediately (as distinct from POST .../cancel, which schedules a
     * cancellation at period end and is not what "Cancel" in GatewayForce means).
     */
    public static SubscriptionResult cancelSubscription(String namedCredential, String subscriptionId) {
        return send(namedCredential, 'DELETE', PATH_SUBSCRIPTIONS + EncodingUtil.urlEncode(subscriptionId, 'UTF-8'), null);
    }

    // ------------------------------------------------------------------ charge a full cycle now

    /**
     * Bills this subscription's own regular price right now, as a standalone invoice, without
     * touching its real billing cycle at all.
     *
     * Used only by PayForceAutoChargeTestService, and only against a Sandbox gateway connection, so
     * an admin can watch a real Stripe test-mode charge land and the matching invoice.paid webhook
     * update Salesforce within a couple of minutes, instead of waiting for a real billing date.
     * PayForceWebhookResourceGuest / PayForceRecurringWebhookEventHandler are not touched - they handle
     * whatever webhook this produces exactly as they would for a normal renewal.
     *
     * WHY NOT billing_cycle_anchor=now (this method used to do exactly that, as forceImmediateRenewal)
     *   POST /v1/subscriptions/{id} with billing_cycle_anchor=now and proration_behavior=always_invoice
     *   is Stripe's own documented way to force an immediate invoice - but "immediate" there means
     *   Stripe invoices for whatever sliver of time is left between the OLD anchor and now, not the
     *   plan's full price. Confirmed live against this org's own sandbox, not assumed: a subscription
     *   renewed this way produced a 7-cent and a 15-cent invoice on two separate runs, not $999 - a
     *   genuine proration, not a bug in how the amount was read back afterwards. There is no
     *   parameter combination on that endpoint that both invoices immediately and charges the full
     *   price; resetting the anchor and prorating against it are the same knob.
     *
     * WHY NOT A STRIPE TEST CLOCK
     *   Test clocks can only advance a customer created under one from the start - the test_clock
     *   parameter on customer creation - confirmed against Stripe's own documentation. Every
     *   Recurring_Payment__c already in this org was set up through a real Checkout Session with no
     *   test clock attached, so one cannot be retrofitted onto it; a test clock could only simulate a
     *   brand new subscription created purely for that purpose, which is a different subscription
     *   from the one this tool exists to test.
     *
     * WHAT THIS DOES INSTEAD
     *   Stripe's own create-invoice documentation is explicit that an invoice created with
     *   `subscription` set "will only include pending invoice items for that subscription" and that
     *   doing so leaves "the subscription's billing cycle and regular subscription events" untouched
     *   - Stripe's own documented way to bill a subscription customer once, outside their normal
     *   cycle, at whatever amount the invoice item names:
     *     1. Read the subscription's own first item price back from Stripe as a raw amount and
     *        currency (retrieveSubscription) - see SubscriptionResult.priceUnitAmount's own comment
     *        on why this travels as a number rather than a Price id to re-resolve.
     *     2. Create an Invoice Item for that same amount, tied to the subscription.
     *     3. Create an Invoice for the subscription (pulls in the item from step 2), finalize it, and
     *        pay it - a genuine charge against the same payment method the subscription already
     *        bills, at the plan's full amount, producing the same invoice.paid webhook a real renewal
     *        would.
     */
    public static InvoiceChargeResult chargeFullCycleNow(String namedCredential, String subscriptionId) {
        InvoiceChargeResult out = new InvoiceChargeResult();

        SubscriptionResult subscription = retrieveSubscription(namedCredential, subscriptionId);
        if (!subscription.success) {
            out.errorMessage = String.isBlank(subscription.errorMessage)
                ? 'Stripe does not recognise that subscription.' : subscription.errorMessage;
            return out;
        }
        if (subscription.priceUnitAmount == null || String.isBlank(subscription.priceCurrency)) {
            out.errorMessage = 'This subscription has no price Stripe can re-invoice.';
            return out;
        }

        RawCallResult item = post(namedCredential, PATH_INVOICE_ITEMS, new Map<String, String>{
            'customer' => subscription.customerId,
            'subscription' => subscriptionId,
            'amount' => String.valueOf(subscription.priceUnitAmount),
            'currency' => subscription.priceCurrency,
            'description' => 'GatewayForce test charge - full cycle amount, out of cycle'
        });
        if (item.payload == null) {
            out.errorMessage = item.errorMessage;
            return out;
        }

        RawCallResult invoice = post(namedCredential, PATH_INVOICES, new Map<String, String>{
            'customer' => subscription.customerId,
            'subscription' => subscriptionId,
            'collection_method' => 'charge_automatically'
        });
        if (invoice.payload == null) {
            out.errorMessage = invoice.errorMessage;
            return out;
        }
        String invoiceId = str(invoice.payload.get('id'));
        if (String.isBlank(invoiceId)) {
            out.errorMessage = 'Stripe did not return an invoice id.';
            return out;
        }
        String encodedInvoiceId = EncodingUtil.urlEncode(invoiceId, 'UTF-8');

        RawCallResult finalized = post(namedCredential, PATH_INVOICES + '/' + encodedInvoiceId + '/finalize', null);
        if (finalized.payload == null) {
            out.errorMessage = finalized.errorMessage;
            return out;
        }

        RawCallResult paid = post(namedCredential, PATH_INVOICES + '/' + encodedInvoiceId + '/pay', null);
        if (paid.payload == null) {
            out.errorMessage = paid.errorMessage;
            return out;
        }

        out.invoiceId = invoiceId;
        out.currencyCode = str(paid.payload.get('currency'));
        Object amountPaid = paid.payload.get('amount_paid');
        out.amount = (amountPaid == null) ? null : majorUnits(Long.valueOf(String.valueOf(amountPaid)), out.currencyCode);
        out.status = str(paid.payload.get('status'));
        out.success = (out.status == 'paid');
        if (!out.success) {
            out.errorMessage = 'Stripe did not confirm the invoice as paid (status ' + out.status + ').';
        }
        return out;
    }

    // ------------------------------------------------------------------ transport

    private static SubscriptionResult send(String namedCredential, String method, String path, String body) {
        SubscriptionResult out = new SubscriptionResult();

        HttpRequest request = new HttpRequest();
        request.setEndpoint(CALLOUT_PREFIX + namedCredential + path);
        request.setMethod(method);
        request.setHeader('Accept', 'application/json');
        request.setTimeout(TIMEOUT_MS);
        if (body != null) {
            request.setHeader('Content-Type', FORM_CONTENT_TYPE);
            request.setBody(body);
        }

        HttpResponse response;
        try {
            response = new Http().send(request);
        } catch (System.CalloutException e) {
            out.errorMessage = e.getMessage();
            return out;
        }

        Map<String, Object> payload = parse(response.getBody());
        if (payload != null && payload.get('error') instanceof Map<String, Object>) {
            Map<String, Object> err = (Map<String, Object>) payload.get('error');
            out.errorMessage = str(err.get('message'));
            return out;
        }
        if (response.getStatusCode() < 200 || response.getStatusCode() >= 300 || payload == null) {
            out.errorMessage = String.isBlank(response.getBody())
                ? 'Stripe returned HTTP ' + response.getStatusCode() + ' with no response body.'
                : response.getBody();
            return out;
        }

        out.subscriptionId = str(payload.get('id'));
        out.customerId = str(payload.get('customer'));
        out.status = str(payload.get('status'));
        Object periodEnd = payload.get('current_period_end');
        if (periodEnd != null) {
            // Stripe reports current_period_end as Unix seconds.
            out.currentPeriodEnd = Datetime.newInstance(Long.valueOf(String.valueOf(periodEnd)) * 1000);
        }
        applyFirstItemPrice(payload, out);
        out.success = true;
        return out;
    }

    /**
     * subscription.items.data[0].price.{unit_amount,currency}, embedded on a Subscription response
     * without needing to ask for it via expand[] - confirmed live against this org's own sandbox.
     * Absent (both fields left null) for a response this shape does not apply to, or a subscription
     * with no items, neither of which chargeFullCycleNow can do anything useful with either.
     */
    private static void applyFirstItemPrice(Map<String, Object> subscription, SubscriptionResult out) {
        Object items = subscription.get('items');
        if (!(items instanceof Map<String, Object>)) {
            return;
        }
        Object data = ((Map<String, Object>) items).get('data');
        if (!(data instanceof List<Object>) || ((List<Object>) data).isEmpty()) {
            return;
        }
        Object first = ((List<Object>) data)[0];
        if (!(first instanceof Map<String, Object>)) {
            return;
        }
        Object price = ((Map<String, Object>) first).get('price');
        if (!(price instanceof Map<String, Object>)) {
            return;
        }
        Object unitAmount = ((Map<String, Object>) price).get('unit_amount');
        if (unitAmount != null) {
            out.priceUnitAmount = Long.valueOf(String.valueOf(unitAmount));
        }
        out.priceCurrency = str(((Map<String, Object>) price).get('currency'));
    }

    /** What a raw POST (invoice item / invoice / finalize / pay) tells chargeFullCycleNow. */
    private class RawCallResult {
        private Map<String, Object> payload;
        private String errorMessage;
    }

    /** A generic Stripe POST that does not fit any of this class's own wrapper shapes. */
    private static RawCallResult post(String namedCredential, String path, Map<String, String> form) {
        RawCallResult out = new RawCallResult();

        HttpRequest request = new HttpRequest();
        request.setEndpoint(CALLOUT_PREFIX + namedCredential + path);
        request.setMethod('POST');
        request.setHeader('Accept', 'application/json');
        request.setTimeout(TIMEOUT_MS);
        if (form != null) {
            request.setHeader('Content-Type', FORM_CONTENT_TYPE);
            request.setBody(encode(form));
        }

        HttpResponse response;
        try {
            response = new Http().send(request);
        } catch (System.CalloutException e) {
            out.errorMessage = e.getMessage();
            return out;
        }

        Map<String, Object> payload = parse(response.getBody());
        if (payload != null && payload.get('error') instanceof Map<String, Object>) {
            out.errorMessage = str(((Map<String, Object>) payload.get('error')).get('message'));
            return out;
        }
        if (response.getStatusCode() < 200 || response.getStatusCode() >= 300 || payload == null) {
            out.errorMessage = String.isBlank(response.getBody())
                ? 'Stripe returned HTTP ' + response.getStatusCode() + ' with no response body.'
                : response.getBody();
            return out;
        }
        out.payload = payload;
        return out;
    }

    // ------------------------------------------------------------------ helpers

    /** Mirrors PayForceStripeAdapter.minorUnits exactly, so the two adapters convert money identically. */
    @TestVisible
    private static Long minorUnits(Decimal amount, String currencyCode) {
        String code = String.isBlank(currencyCode) ? 'USD' : currencyCode.trim().toUpperCase();
        if (ZERO_DECIMAL.contains(code)) {
            return amount.setScale(0, System.RoundingMode.HALF_UP).longValue();
        }
        return (amount * 100).setScale(0, System.RoundingMode.HALF_UP).longValue();
    }

    private static String encode(Map<String, String> form) {
        List<String> pairs = new List<String>();
        for (String key : form.keySet()) {
            String value = form.get(key);
            if (value == null) {
                continue;
            }
            pairs.add(EncodingUtil.urlEncode(key, 'UTF-8') + '=' + EncodingUtil.urlEncode(value, 'UTF-8'));
        }
        return String.join(pairs, '&');
    }

    private static String idempotencyKey(List<String> parts) {
        Blob digest = Crypto.generateDigest('SHA-256', Blob.valueOf(String.join(parts, '|')));
        return EncodingUtil.convertToHex(digest);
    }

    private static Map<String, Object> parse(String body) {
        if (String.isBlank(body)) {
            return null;
        }
        try {
            Object parsed = JSON.deserializeUntyped(body);
            return (parsed instanceof Map<String, Object>) ? (Map<String, Object>) parsed : null;
        } catch (Exception e) {
            return null;
        }
    }

    private static String str(Object value) {
        return (value == null) ? null : String.valueOf(value);
    }
}