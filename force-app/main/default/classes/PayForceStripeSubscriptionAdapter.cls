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
        out.success = true;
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
