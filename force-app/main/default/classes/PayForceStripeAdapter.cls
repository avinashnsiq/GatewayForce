/**
 * Speaks Stripe.
 *
 * PayForceGatewayService talks a generic JSON dialect that suits a gateway we control. Stripe does
 * not speak it: bodies are form-encoded rather than JSON, amounts are integers in the currency's
 * minor unit, an authorization is a PaymentIntent with capture_method=manual, and failures come
 * back nested under an "error" object rather than as a success flag. Rather than bend the generic
 * client into something that half-fits both, this class owns the Stripe shape end to end and hands
 * back the same AuthResult the rest of the app already understands.
 *
 * No key is handled here. Every request goes to callout:<NamedCredential>, and the Named Credential
 * merges the secret key into the Authorization header from the encrypted credential store. That is
 * why nothing in this file reads, logs or accepts an API key.
 */
public with sharing class PayForceStripeAdapter {

    public static final String GATEWAY_NAME = 'Stripe';

    private static final String CALLOUT_PREFIX = 'callout:';
    private static final String PATH_INTENTS = '/v1/payment_intents';
    private static final String PATH_REFUNDS = '/v1/refunds';
    private static final String PATH_BALANCE = '/v1/balance';
    private static final String PATH_EVENTS = '/v1/events/';
    private static final String PATH_SESSIONS = '/v1/checkout/sessions';
    private static final Integer TIMEOUT_MS = 60000;
    private static final String FORM_CONTENT_TYPE = 'application/x-www-form-urlencoded;charset=UTF-8';

    private static final Integer TOKEN_MAX = 255; // Gateway_Transaction_Token__c
    private static final Integer CODE_MAX = 50; // Gateway_Response_Code__c
    private static final Integer MESSAGE_MAX = 32768; // Gateway_Error_Message__c

    /** A run this long is card-shaped. It never belongs in a field, a log or an audit row. */
    private static final Pattern PAN_SHAPED_DIGIT_RUN = Pattern.compile('[0-9]{12,19}');
    private static final String REDACTED = '[redacted]';

    /**
     * Currencies Stripe bills in whole units. For every other currency the API wants cents, so
     * 12.34 USD travels as 1234 while 1234 JPY travels as 1234.
     */
    private static final Set<String> ZERO_DECIMAL = new Set<String>{
        'BIF', 'CLP', 'DJF', 'GNF', 'JPY', 'KMF', 'KRW', 'MGA',
        'PYG', 'RWF', 'UGX', 'VND', 'VUV', 'XAF', 'XOF', 'XPF'
    };

    /**
     * PaymentIntent states that mean the money is secured. requires_capture is the expected answer
     * to an authorization; succeeded is what a capture returns; processing is an async method still
     * settling, which is a success from the caller's point of view because nothing was declined.
     */
    /*
     * requires_capture and processing are PaymentIntent states (authorize, capture); succeeded
     * covers both; pending is a Refund-only state for a method that settles asynchronously - added
     * so refund() keeps the promise its own doc makes rather than reporting an accepted refund as a
     * failure because the money has not finished moving yet.
     */
    private static final Set<String> HEALTHY_STATUSES = new Set<String>{
        'requires_capture', 'succeeded', 'processing', 'pending'
    };

    // ------------------------------------------------------------------ authorize

    /**
     * Creates a PaymentIntent and confirms it without taking the money, which is Stripe's
     * equivalent of an authorization.
     *
     * allow_redirects is switched off deliberately. Redirect-based methods would demand a
     * return_url and bounce the payer out to a bank page, and this call is made server-side with no
     * browser to send anywhere.
     */
    public static PayForceGatewayService.AuthResult authorize(
        String namedCredential, Decimal amount, String currencyCode, String paymentMethodToken
    ) {
        return authorize(namedCredential, amount, currencyCode, paymentMethodToken, null);
    }

    /**
     * As authorize above, told what makes this charge distinct from every other one.
     *
     * The scope matters more than it looks. Without it the idempotency key is a digest of amount,
     * currency and payment method, so two different customers paying the same amount with the same
     * saved card produce the same key, and Stripe answers the second one by replaying the first
     * intent instead of charging. The caller passes something unique to the payment - a link token,
     * a request id - and the collision disappears.
     */
    public static PayForceGatewayService.AuthResult authorize(
        String namedCredential, Decimal amount, String currencyCode, String paymentMethodToken,
        String idempotencyScope
    ) {
        Map<String, String> form = new Map<String, String>{
            'amount' => String.valueOf(minorUnits(amount, currencyCode)),
            'currency' => currencyCode.toLowerCase(),
            'payment_method' => paymentMethodToken,
            'confirm' => 'true',
            'capture_method' => 'manual',
            'automatic_payment_methods[enabled]' => 'true',
            'automatic_payment_methods[allow_redirects]' => 'never'
        };
        return send(
            'POST',
            CALLOUT_PREFIX + namedCredential + PATH_INTENTS,
            encode(form),
            idempotencyKey(new List<String>{
                'auth', String.isBlank(idempotencyScope) ? '' : idempotencyScope,
                paymentMethodToken, currencyCode, String.valueOf(amount)
            })
        );
    }

    // ------------------------------------------------------------------ capture

    /** Settles a PaymentIntent that authorize() left holding the funds. */
    public static PayForceGatewayService.AuthResult capture(
        String namedCredential, String intentId, Decimal amount, String currencyCode
    ) {
        Map<String, String> form = new Map<String, String>{
            'amount_to_capture' => String.valueOf(minorUnits(amount, currencyCode))
        };
        return send(
            'POST',
            CALLOUT_PREFIX + namedCredential + PATH_INTENTS + '/' + intentId + '/capture',
            encode(form),
            idempotencyKey(new List<String>{ 'capture', intentId, String.valueOf(amount) })
        );
    }

    // ------------------------------------------------------------------ refund

    /**
     * Returns money against a captured PaymentIntent. A refund reports pending rather than
     * succeeded for methods that settle asynchronously, so both count as accepted.
     */
    public static PayForceGatewayService.AuthResult refund(
        String namedCredential, String intentId, Decimal amount, String currencyCode
    ) {
        Map<String, String> form = new Map<String, String>{
            'payment_intent' => intentId,
            'amount' => String.valueOf(minorUnits(amount, currencyCode))
        };
        return send(
            'POST',
            CALLOUT_PREFIX + namedCredential + PATH_REFUNDS,
            encode(form),
            idempotencyKey(new List<String>{ 'refund', intentId, String.valueOf(amount) })
        );
    }

    // ------------------------------------------------------------------ hosted checkout

    /**
     * Opens a Stripe-hosted payment page and returns the URL to send the payer to.
     *
     * WHY HOSTED AND NOT STRIPE ELEMENTS
     *   Elements would keep the payer on our page, but it has to load js.stripe.com, and Lightning
     *   only permits an external script from a static resource. A CSP Trusted Site cannot grant
     *   script-src - the org describe has no such field - and Stripe forbids self-hosting its
     *   script. Hosted Checkout removes the problem rather than working around it: Stripe renders
     *   the card form on its own domain, so no card data and no third-party script ever reach a
     *   page we control.
     *
     * capture_method is manual so this behaves like the rest of the app: the payer authorises, and
     * somebody in Salesforce decides when to take the money.
     *
     * @param clientReference the link token, echoed back by Stripe so the return leg can prove
     *                        which payment request a completed session belongs to
     */
    public static SessionResult createCheckoutSession(
        String namedCredential, Decimal amount, String currencyCode, String description,
        String successUrl, String cancelUrl, String clientReference
    ) {
        Map<String, String> form = new Map<String, String>{
            'mode' => 'payment',
            'success_url' => successUrl,
            'cancel_url' => cancelUrl,
            'client_reference_id' => clientReference,
            'payment_intent_data[capture_method]' => 'manual',
            'line_items[0][quantity]' => '1',
            'line_items[0][price_data][currency]' => currencyCode.toLowerCase(),
            'line_items[0][price_data][unit_amount]' => String.valueOf(minorUnits(amount, currencyCode)),
            'line_items[0][price_data][product_data][name]' =>
                String.isBlank(description) ? 'Payment' : description
        };

        HttpRequest request = new HttpRequest();
        request.setEndpoint(CALLOUT_PREFIX + namedCredential + PATH_SESSIONS);
        request.setMethod('POST');
        request.setHeader('Accept', 'application/json');
        request.setHeader('Content-Type', FORM_CONTENT_TYPE);
        /*
         * The return URLs belong in the key. Stripe compares the whole request body against a
         * reused key and refuses it if anything differs, so a key built from amount and reference
         * alone breaks the moment the same link is opened from a different page. Including them
         * keeps the useful property - a double click replays rather than opening two sessions -
         * without pretending two genuinely different requests are the same one.
         */
        request.setHeader('Idempotency-Key', idempotencyKey(new List<String>{
            'session', clientReference, currencyCode, String.valueOf(amount), successUrl, cancelUrl
        }));
        request.setTimeout(TIMEOUT_MS);
        request.setBody(encode(form));

        SessionResult out = new SessionResult();
        HttpResponse response;
        try {
            response = new Http().send(request);
        } catch (System.CalloutException e) {
            out.errorMessage = truncate(scrub(e.getMessage()), MESSAGE_MAX);
            return out;
        }

        Map<String, Object> body = parse(response.getBody());
        if (body != null && body.get('error') instanceof Map<String, Object>) {
            Map<String, Object> err = (Map<String, Object>) body.get('error');
            out.errorMessage = truncate(scrub(str(err.get('message'))), MESSAGE_MAX);
            return out;
        }
        if (response.getStatusCode() < 200 || response.getStatusCode() >= 300 || body == null) {
            out.errorMessage = truncate(scrub(response.getBody()), MESSAGE_MAX);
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

    /**
     * Reads a finished session back from Stripe.
     *
     * The payer returns to us over a URL they could have typed themselves, so the redirect proves
     * nothing. This is what proves it: Stripe is asked what the session actually did, and only its
     * answer is recorded.
     */
    public static SessionResult retrieveCheckoutSession(String namedCredential, String sessionId) {
        SessionResult out = new SessionResult();
        out.sessionId = sessionId;

        HttpRequest request = new HttpRequest();
        request.setEndpoint(CALLOUT_PREFIX + namedCredential + PATH_SESSIONS + '/' +
            EncodingUtil.urlEncode(sessionId, 'UTF-8'));
        request.setMethod('GET');
        request.setHeader('Accept', 'application/json');
        request.setTimeout(TIMEOUT_MS);

        HttpResponse response;
        try {
            response = new Http().send(request);
        } catch (System.CalloutException e) {
            out.errorMessage = truncate(scrub(e.getMessage()), MESSAGE_MAX);
            return out;
        }
        if (response.getStatusCode() != 200) {
            out.errorMessage = 'Stripe does not recognise that checkout session.';
            return out;
        }

        Map<String, Object> body = parse(response.getBody());
        if (body == null) {
            out.errorMessage = 'Stripe returned something that is not a session.';
            return out;
        }

        out.paymentStatus = str(body.get('payment_status'));
        out.clientReference = str(body.get('client_reference_id'));
        out.paymentIntentId = str(body.get('payment_intent'));
        out.amountTotal = (body.get('amount_total') == null)
            ? null
            : Decimal.valueOf(String.valueOf(body.get('amount_total')));
        out.currencyCode = str(body.get('currency'));
        // unpaid is the honest answer for a manual-capture session: the card is authorised and the
        // money is held, but Stripe has not taken it, so it does not call that paid.
        out.success = 'paid'.equals(out.paymentStatus)
            || ('unpaid'.equals(out.paymentStatus) && String.isNotBlank(out.paymentIntentId));
        if (!out.success) {
            out.errorMessage = 'The payer did not complete the checkout.';
        }
        return out;
    }

    /** What a hosted checkout session tells us, before and after the payer visits it. */
    public class SessionResult {
        @AuraEnabled public Boolean success = false;
        @AuraEnabled public String sessionId;
        @AuraEnabled public String url;
        @AuraEnabled public String paymentStatus;
        @AuraEnabled public String paymentIntentId;
        @AuraEnabled public String clientReference;
        @AuraEnabled public Decimal amountTotal;
        @AuraEnabled public String currencyCode;
        @AuraEnabled public String errorMessage;
    }

    // ------------------------------------------------------------------ connection test

    /**
     * Asks Stripe who we are. /v1/balance needs nothing but a valid secret key, so a 200 proves the
     * key reached Stripe and was accepted, and a 401 proves it did not.
     */
    public static PayForceGatewayService.AuthResult ping(String namedCredential) {
        return send('GET', CALLOUT_PREFIX + namedCredential + PATH_BALANCE, null, null);
    }

    // ------------------------------------------------------------------ webhook verification

    /**
     * Re-reads one event straight from Stripe.
     *
     * Webhook payloads arrive over the open internet and anyone can post to the endpoint, so the
     * body is treated as a rumour rather than a fact: it supplies an event id, and the truth is
     * whatever Stripe returns when asked about it with our own key. That check needs no shared
     * signing secret, which matters because a secret held in the encrypted credential store can
     * never be read back into Apex to verify an HMAC.
     *
     * @return the event as Stripe reports it, or null if Stripe does not know the id
     */
    public static Map<String, Object> fetchEvent(String namedCredential, String eventId) {
        HttpRequest request = new HttpRequest();
        request.setEndpoint(CALLOUT_PREFIX + namedCredential + PATH_EVENTS + eventId);
        request.setMethod('GET');
        request.setHeader('Accept', 'application/json');
        request.setTimeout(TIMEOUT_MS);

        HttpResponse response;
        try {
            response = new Http().send(request);
        } catch (System.CalloutException e) {
            return null;
        }
        if (response.getStatusCode() != 200) {
            return null;
        }
        try {
            Object parsed = JSON.deserializeUntyped(response.getBody());
            return (parsed instanceof Map<String, Object>) ? (Map<String, Object>) parsed : null;
        } catch (Exception e) {
            return null;
        }
    }

    // ------------------------------------------------------------------ transport

    private static PayForceGatewayService.AuthResult send(
        String method, String endpoint, String body, String idempotencyKey
    ) {
        HttpRequest request = new HttpRequest();
        request.setEndpoint(endpoint);
        request.setMethod(method);
        request.setHeader('Accept', 'application/json');
        request.setTimeout(TIMEOUT_MS);

        if (body != null) {
            request.setHeader('Content-Type', FORM_CONTENT_TYPE);
            request.setBody(body);
        }
        if (String.isNotBlank(idempotencyKey)) {
            // A deterministic digest, so a retried charge is recognised by Stripe rather than
            // taken twice. No Authorization header is set here: the Named Credential supplies it.
            request.setHeader('Idempotency-Key', idempotencyKey);
        }

        try {
            return interpret(new Http().send(request));
        } catch (System.CalloutException e) {
            PayForceGatewayService.AuthResult result = new PayForceGatewayService.AuthResult();
            result.success = false;
            result.responseCode = 'CALLOUT_ERROR';
            result.errorMessage = truncate(scrub(e.getMessage()), MESSAGE_MAX);
            return result;
        }
    }

    /**
     * Turns a Stripe response into an AuthResult.
     *
     * Stripe reports a decline two different ways. A card refused at authorization comes back as
     * HTTP 402 with an error object; a PaymentIntent that ends in requires_payment_method comes
     * back as HTTP 200 with no error at all. Both are failures, so status is checked even when the
     * call itself succeeded.
     */
    private static PayForceGatewayService.AuthResult interpret(HttpResponse response) {
        PayForceGatewayService.AuthResult result = new PayForceGatewayService.AuthResult();
        Map<String, Object> body = parse(response.getBody());

        if (body != null && body.get('error') instanceof Map<String, Object>) {
            Map<String, Object> err = (Map<String, Object>) body.get('error');
            result.success = false;
            result.responseCode = truncate(
                firstNonBlank(new List<String>{ str(err.get('decline_code')), str(err.get('code')), str(err.get('type')),
                    String.valueOf(response.getStatusCode()) }),
                CODE_MAX
            );
            result.errorMessage = truncate(scrub(str(err.get('message'))), MESSAGE_MAX);
            return result;
        }

        if (response.getStatusCode() < 200 || response.getStatusCode() >= 300) {
            result.success = false;
            result.responseCode = truncate(String.valueOf(response.getStatusCode()), CODE_MAX);
            result.errorMessage = truncate(scrub(response.getBody()), MESSAGE_MAX);
            return result;
        }

        String status = (body == null) ? null : str(body.get('status'));
        result.transactionToken = (body == null) ? null : truncate(str(body.get('id')), TOKEN_MAX);
        result.responseCode = truncate(String.isBlank(status) ? String.valueOf(response.getStatusCode()) : status, CODE_MAX);

        // /v1/balance answers 200 with no status at all; that is still a healthy call.
        result.success = String.isBlank(status) ? true : HEALTHY_STATUSES.contains(status);
        if (!result.success) {
            result.errorMessage = truncate('Stripe left the payment in state "' + status + '".', MESSAGE_MAX);
        }
        return result;
    }

    // ------------------------------------------------------------------ helpers

    /**
     * Converts a decimal amount into the integer Stripe expects. Rounding is half-up at the
     * currency's own precision, so 12.345 USD becomes 1235 rather than silently truncating a cent
     * off the merchant's takings.
     */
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

    private static String firstNonBlank(List<String> candidates) {
        for (String candidate : candidates) {
            if (String.isNotBlank(candidate)) {
                return candidate;
            }
        }
        return null;
    }

    /** Stripe never returns a full card number, but a gateway is not a reason to stop checking. */
    private static String scrub(String value) {
        if (String.isBlank(value)) {
            return value;
        }
        return PAN_SHAPED_DIGIT_RUN.matcher(value).replaceAll(REDACTED);
    }

    private static String truncate(String value, Integer maxLength) {
        if (value == null || value.length() <= maxLength) {
            return value;
        }
        return value.substring(0, maxLength);
    }
}