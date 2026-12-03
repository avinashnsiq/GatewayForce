/**
 * PayForcePayPalAdapter
 * ---------------------
 * The only class that speaks PayPal's own wire format. PayForceGatewayService calls this the same
 * way it calls PayForceStripeAdapter, and nothing outside this pair of classes builds a PayPal
 * request body or reads one of its responses.
 *
 * WHY THIS GATEWAY NEEDS ITS OWN OAUTH STEP, UNLIKE STRIPE OR AUTHORIZE.NET
 *   Stripe's secret key IS the credential on every call - the Named Credential injects it as the
 *   Basic username and Apex never touches it. Authorize.Net's merchantAuthentication travels in the
 *   body, which the Named Credential cannot reach, so PayForceCredentialService duplicates the two
 *   values onto hidden fields Apex reads directly. PayPal is a third shape again: the Client ID and
 *   Secret are not sent on every call at all - they authenticate exactly one request, POST
 *   /v1/oauth2/token, which trades them for a short-lived bearer access token, and every other call
 *   (create an order, capture it, refund it, verify a webhook) is authenticated with that token
 *   instead. That token is not a secret in the same sense the Client ID/Secret are - it expires in
 *   a few hours and is scoped to this one merchant - so building it in Apex from the two hidden
 *   fields (the same duplication Authorize.Net already needed - see PayPal_Client_Id__c's field
 *   description) and holding it only for the life of one transaction is the same posture already
 *   accepted for Authorize.Net, not a new exception to the security model.
 *
 * WHAT IS INTENTIONALLY NOT HERE
 *   No card number, no bank account number, no CVV - PayPal is a redirect/approval flow, so this
 *   class never receives an instrument at all. The only thing that identifies a payer's PayPal
 *   account is the order id PayPal itself mints and the approval PayPal collects on its own page.
 *
 * UNVERIFIED
 *   Never exercised against a live PayPal sandbox from this codebase. The request/response shapes
 *   below follow PayPal's published Orders v2 and Webhooks v1 documentation; field names that
 *   differ in practice would surface as a parse falling through to "not found" rather than a
 *   silent wrong answer, because every read here is defensive (see mapValue/asMap).
 */
public with sharing class PayForcePayPalAdapter {

    /** Public so PayForceGatewayService can recognise this gateway without a string literal of its own. */
    public static final String GATEWAY_NAME = 'PayPal';

    private static final String CALLOUT_PREFIX = 'callout:';
    private static final String TOKEN_PATH = '/v1/oauth2/token';
    private static final String ORDERS_PATH = '/v2/checkout/orders';
    private static final String VERIFY_WEBHOOK_PATH = '/v1/notifications/verify-webhook-signature';
    private static final String HTTP_POST = 'POST';
    private static final String HTTP_GET = 'GET';
    private static final Integer CALLOUT_TIMEOUT_MS = 60000;

    private static final String CREDENTIALS_MISSING_MESSAGE =
        'This PayPal connection has no Client ID / Secret saved yet. Save them in Config Hub, ' +
        'Keys & Secrets, before taking a payment.';

    public class PayPalException extends Exception {
    }

    /** What createOrder hands back: an order id and the URL the payer must be sent to, or an error. */
    public class OrderResult {
        @AuraEnabled public Boolean success;
        @AuraEnabled public String orderId;
        @AuraEnabled public String approvalUrl;
        /**
         * The "payer-action" link PayPal returns when a Card Fields order needs a 3-D Secure
         * challenge it could not complete inline - status PAYER_ACTION_REQUIRED. Null for the
         * ordinary CHANNEL_CARD outcome (no challenge needed) and always null for CHANNEL_REDIRECT,
         * whose own approvalUrl already covers where the payer goes next. See createOrder's own
         * header on why this is a separate field from approvalUrl rather than reusing it.
         */
        @AuraEnabled public String payerActionUrl;
        @AuraEnabled public String errorMessage;
    }

    /** verify-webhook-signature's own verdict, read by PayForcePayPalWebhookVerifier. */
    public class VerificationResult {
        public Boolean verified;
        public String errorMessage;
    }

    // ------------------------------------------------------------------ access token

    /**
     * Trades the Client ID/Secret for a bearer token good for a few hours. Called once per
     * transaction; nothing here caches it beyond that, so every checkout or webhook delivery asks
     * PayPal fresh rather than risking a stale or revoked token.
     */
    @TestVisible
    private static String accessToken(Gateway_Connection__c gateway) {
        if (String.isBlank(gateway.PayPal_Client_Id__c) || String.isBlank(gateway.PayPal_Client_Secret__c)) {
            throw new PayPalException(CREDENTIALS_MISSING_MESSAGE);
        }
        String namedCredential = requireNamedCredential(gateway);

        HttpRequest request = new HttpRequest();
        request.setEndpoint(CALLOUT_PREFIX + namedCredential + TOKEN_PATH);
        request.setMethod(HTTP_POST);
        // Built here, not by the Named Credential: see this class's own header for why the Client
        // ID/Secret pair authenticates only this one call rather than every call the way it would
        // for a Basic-protocol gateway.
        request.setHeader(
            'Authorization',
            'Basic ' + EncodingUtil.base64Encode(
                Blob.valueOf(gateway.PayPal_Client_Id__c.trim() + ':' + gateway.PayPal_Client_Secret__c.trim())
            )
        );
        request.setHeader('Content-Type', 'application/x-www-form-urlencoded');
        request.setTimeout(CALLOUT_TIMEOUT_MS);
        request.setBody('grant_type=client_credentials');

        HttpResponse response;
        try {
            response = new Http().send(request);
        } catch (System.CalloutException e) {
            throw new PayPalException('Could not reach PayPal to authenticate: ' + e.getMessage());
        }
        if (response.getStatusCode() != 200) {
            throw new PayPalException(
                'PayPal did not accept this Client ID/Secret (HTTP ' + response.getStatusCode() + ').'
            );
        }
        Map<String, Object> body = asMap(parse(response.getBody()));
        String token = (body == null) ? null : text(body.get('access_token'));
        if (String.isBlank(token)) {
            throw new PayPalException('PayPal did not return an access token.');
        }
        return token;
    }

    // ------------------------------------------------------------------ orders

    /** createOrder's channel argument: the redirect/approval flow this class has always used. */
    public static final String CHANNEL_REDIRECT = 'redirect';
    /**
     * createOrder's channel argument for Card Fields: the payer never leaves this page, so the
     * body carries payment_source.card instead of application_context - see createOrder's header.
     */
    public static final String CHANNEL_CARD = 'card';

    /** As the five-argument createOrder below, for CHANNEL_REDIRECT - every call site before Card Fields existed. */
    public static OrderResult createOrder(
        Gateway_Connection__c gateway, Decimal amount, String currencyCode,
        String linkToken, String returnUrl, String cancelUrl
    ) {
        return createOrder(gateway, amount, currencyCode, linkToken, returnUrl, cancelUrl, CHANNEL_REDIRECT);
    }

    /**
     * Opens an order, in one of two shapes PayPal's Orders v2 API treats as genuinely different
     * requests - not a cosmetic difference in the same body.
     *
     * CHANNEL_REDIRECT (unchanged): application_context.return_url/cancel_url, asking PayPal for
     * an "approve" link the payer is sent to on PayPal's own page - the flow this class has always
     * used, still what a merchant not on Card Fields gets.
     *
     * CHANNEL_CARD (Card Fields): no application_context at all - that key is specific to the
     * redirect/approval flow and does not apply once the card is being collected on this page.
     * Instead the body carries payment_source.card.experience_context (still return_url/cancel_url,
     * but nested here rather than top-level) and payment_source.card.attributes.verification.method
     * = SCA_WHEN_REQUIRED, PayPal's own default: a 3-D Secure challenge is asked for only when the
     * card issuer's region requires it, not unconditionally (SCA_ALWAYS). No card number, expiry or
     * CVV is ever put in this body - Card Fields attaches those itself, from its own hosted iframes,
     * when the payer's browser calls cardField.submit() against the orderId this returns; Apex never
     * receives them, the same PCI posture Stripe's split Elements already have on this page.
     *
     * A CHANNEL_CARD order can come back PAYER_ACTION_REQUIRED rather than the usual CREATED/
     * APPROVED - the issuer needs the 3-D Secure challenge return_url/cancel_url above are for.
     * OrderResult.payerActionUrl carries that link when present; approvalUrl is never set for this
     * channel, since there is no ordinary "approve on PayPal's page" step to send the payer to.
     *
     * @param linkToken  Payment_Link__c.Link_Token__c, sent as PayPal's reference_id so the order
     *                   can be tied back to this link if it is ever inspected on PayPal's side.
     * @param returnUrl  where PayPal sends the payer back after approval, or after a 3-D Secure
     *                   challenge for CHANNEL_CARD - the checkout page's own URL either way.
     * @param cancelUrl  where PayPal sends the payer back if they cancel instead of approving.
     * @param channel    CHANNEL_REDIRECT or CHANNEL_CARD. Null or anything else is treated as
     *                   CHANNEL_REDIRECT, so every call site that predates Card Fields keeps its
     *                   existing behaviour without having to pass this argument at all.
     */
    public static OrderResult createOrder(
        Gateway_Connection__c gateway, Decimal amount, String currencyCode,
        String linkToken, String returnUrl, String cancelUrl, String channel
    ) {
        Boolean isCardChannel = CHANNEL_CARD.equalsIgnoreCase(channel);

        OrderResult out = new OrderResult();
        String namedCredential = requireNamedCredential(gateway);
        String token;
        try {
            token = accessToken(gateway);
        } catch (PayPalException e) {
            out.success = false;
            out.errorMessage = e.getMessage();
            return out;
        }

        Map<String, Object> amountMap = new Map<String, Object>{
            'currency_code' => currencyCode,
            'value' => amount.setScale(2, System.RoundingMode.HALF_UP).toPlainString()
        };
        Map<String, Object> purchaseUnit = new Map<String, Object>{
            'amount' => amountMap
        };
        if (String.isNotBlank(linkToken)) {
            // PayPal's reference_id is capped at 256 characters; the link token is 64 hex characters.
            purchaseUnit.put('reference_id', linkToken.left(256));
        }
        Map<String, Object> body = new Map<String, Object>{
            'intent' => 'CAPTURE',
            'purchase_units' => new List<Object>{ purchaseUnit }
        };

        if (isCardChannel) {
            Map<String, Object> experienceContext = new Map<String, Object>{
                'shipping_preference' => 'NO_SHIPPING'
            };
            if (String.isNotBlank(returnUrl)) {
                experienceContext.put('return_url', returnUrl);
            }
            if (String.isNotBlank(cancelUrl)) {
                experienceContext.put('cancel_url', cancelUrl);
            }
            body.put('payment_source', new Map<String, Object>{
                'card' => new Map<String, Object>{
                    'attributes' => new Map<String, Object>{
                        'verification' => new Map<String, Object>{ 'method' => 'SCA_WHEN_REQUIRED' }
                    },
                    'experience_context' => experienceContext
                }
            });
        } else {
            Map<String, Object> applicationContext = new Map<String, Object>();
            if (String.isNotBlank(returnUrl)) {
                applicationContext.put('return_url', returnUrl);
            }
            if (String.isNotBlank(cancelUrl)) {
                applicationContext.put('cancel_url', cancelUrl);
            }
            applicationContext.put('user_action', 'PAY_NOW');
            applicationContext.put('shipping_preference', 'NO_SHIPPING');
            body.put('application_context', applicationContext);
        }

        HttpRequest request = new HttpRequest();
        request.setEndpoint(CALLOUT_PREFIX + namedCredential + ORDERS_PATH);
        request.setMethod(HTTP_POST);
        request.setHeader('Authorization', 'Bearer ' + token);
        request.setHeader('Content-Type', 'application/json');
        // Safe to retransmit: a deterministic digest of what the order is for, so retrying this
        // exact request never opens two orders for the same link. The channel is part of the
        // digest so a redirect retry and a card retry of the same link/amount never collide.
        request.setHeader('PayPal-Request-Id', idempotencyKey(new List<String>{
            'order', String.valueOf(channel), String.valueOf(linkToken), currencyCode, String.valueOf(amountMap.get('value'))
        }));
        request.setTimeout(CALLOUT_TIMEOUT_MS);
        request.setBody(JSON.serialize(body));

        HttpResponse response;
        try {
            response = new Http().send(request);
        } catch (System.CalloutException e) {
            out.success = false;
            out.errorMessage = 'Could not reach PayPal: ' + e.getMessage();
            return out;
        }

        Map<String, Object> payload = asMap(parse(response.getBody()));
        if (response.getStatusCode() != 201 && response.getStatusCode() != 200) {
            out.success = false;
            out.errorMessage = errorMessageFrom(payload, response);
            return out;
        }
        if (payload == null) {
            out.success = false;
            out.errorMessage = 'PayPal returned an order with no readable body.';
            return out;
        }

        out.orderId = text(payload.get('id'));
        if (isCardChannel) {
            // No approval link to look for on this channel - see this method's own header. A
            // PAYER_ACTION_REQUIRED order still has an orderId; the payer-action link is what the
            // page needs next, not a failure.
            out.payerActionUrl = payerActionLinkFrom(payload);
            out.success = String.isNotBlank(out.orderId);
            if (!out.success) {
                out.errorMessage = 'PayPal accepted the order but returned no order id.';
            }
        } else {
            out.approvalUrl = approveLinkFrom(payload);
            out.success = String.isNotBlank(out.orderId) && String.isNotBlank(out.approvalUrl);
            if (!out.success) {
                out.errorMessage = 'PayPal accepted the order but did not return an approval link.';
            }
        }
        return out;
    }

    /**
     * Takes the money for an order the payer has already approved on PayPal's page.
     *
     * The capture id - not the order id - becomes AuthResult.transactionToken: it is what PayPal's
     * own refund endpoint and CAPTURE.* webhooks both key on, so recording anything else here would
     * mean re-deriving it later from the order just to issue a refund.
     */
    public static PayForceGatewayService.AuthResult captureOrder(Gateway_Connection__c gateway, String orderId) {
        PayForceGatewayService.AuthResult out = new PayForceGatewayService.AuthResult();
        if (String.isBlank(orderId)) {
            out.success = false;
            out.errorMessage = 'No PayPal order id was supplied to capture.';
            return out;
        }
        String namedCredential = requireNamedCredential(gateway);
        String token;
        try {
            token = accessToken(gateway);
        } catch (PayPalException e) {
            out.success = false;
            out.errorMessage = e.getMessage();
            return out;
        }

        HttpRequest request = new HttpRequest();
        request.setEndpoint(CALLOUT_PREFIX + namedCredential + ORDERS_PATH + '/' + EncodingUtil.urlEncode(orderId, 'UTF-8') + '/capture');
        request.setMethod(HTTP_POST);
        request.setHeader('Authorization', 'Bearer ' + token);
        request.setHeader('Content-Type', 'application/json');
        // Capturing the same order twice must be a no-op, not a double charge - keyed on the order
        // id alone, since capturing one order is only ever attempted once by this app.
        request.setHeader('PayPal-Request-Id', idempotencyKey(new List<String>{ 'capture', orderId }));
        request.setTimeout(CALLOUT_TIMEOUT_MS);
        request.setBody('{}');

        HttpResponse response;
        try {
            response = new Http().send(request);
        } catch (System.CalloutException e) {
            out.success = false;
            out.errorMessage = 'Could not reach PayPal: ' + e.getMessage();
            return out;
        }

        Map<String, Object> payload = asMap(parse(response.getBody()));
        if (response.getStatusCode() != 200 && response.getStatusCode() != 201) {
            out.success = false;
            out.errorMessage = errorMessageFrom(payload, response);
            out.responseCode = String.valueOf(response.getStatusCode());
            return out;
        }
        if (payload == null) {
            out.success = false;
            out.errorMessage = 'PayPal returned a capture with no readable body.';
            return out;
        }

        Map<String, Object> capture = firstCaptureFrom(payload);
        String captureId = (capture == null) ? null : text(capture.get('id'));
        String captureStatus = (capture == null) ? text(payload.get('status')) : text(capture.get('status'));

        out.transactionToken = captureId;
        out.responseCode = captureStatus;
        // COMPLETED is the ordinary synchronous outcome; PENDING happens for a payment method PayPal
        // itself has to review further (its own docs name a bank-funded payment as one example) and
        // is recorded the same way an accepted-but-unsettled ACH debit already is elsewhere in this
        // app - money is moving, not yet final, and nothing here forces a guess about which.
        out.success = String.isNotBlank(captureId)
            && ('COMPLETED'.equalsIgnoreCase(captureStatus) || 'PENDING'.equalsIgnoreCase(captureStatus));
        if (!out.success) {
            out.errorMessage = errorMessageFrom(payload, response);
        }
        return out;
    }

    // ------------------------------------------------------------------ refund

    /** Full or partial: PayPal accepts an explicit amount either way, so both are the same call. */
    public static PayForceGatewayService.AuthResult refundCapture(
        Gateway_Connection__c gateway, String captureId, Decimal amount, String currencyCode
    ) {
        return refundCapture(gateway, captureId, amount, currencyCode, null);
    }

    /**
     * As above, with the scope that makes this refund its own request to PayPal.
     *
     * PayPal treats a repeated PayPal-Request-Id as the SAME request and replays the first answer. A key
     * built from the capture and the amount alone therefore made a second refund of the same amount on
     * the same capture a silent no-op at PayPal: this app booked it as refunded, PayPal never returned
     * the money. Found by refunding $10, $10 and the $80.58 balance of a $100.58 payment - PayPal listed
     * only two refunds and left the capture PARTIALLY_REFUNDED while Salesforce said Refunded.
     *
     * @param refundScope what had already been refunded when this one was asked for. It changes the moment
     *        a refund is recorded, so a deliberate second refund gets a fresh key, while a double click
     *        or a retry of the same refund (same state) still replays instead of refunding twice.
     */
    public static PayForceGatewayService.AuthResult refundCapture(
        Gateway_Connection__c gateway, String captureId, Decimal amount, String currencyCode, String refundScope
    ) {
        PayForceGatewayService.AuthResult out = new PayForceGatewayService.AuthResult();
        if (String.isBlank(captureId)) {
            out.success = false;
            out.errorMessage = 'No PayPal capture id was supplied to refund.';
            return out;
        }
        String namedCredential = requireNamedCredential(gateway);
        String token;
        try {
            token = accessToken(gateway);
        } catch (PayPalException e) {
            out.success = false;
            out.errorMessage = e.getMessage();
            return out;
        }

        Map<String, Object> body = new Map<String, Object>();
        if (amount != null) {
            body.put('amount', new Map<String, Object>{
                'value' => amount.setScale(2, System.RoundingMode.HALF_UP).toPlainString(),
                'currency_code' => currencyCode
            });
        }

        HttpRequest request = new HttpRequest();
        request.setEndpoint(
            CALLOUT_PREFIX + namedCredential + '/v2/payments/captures/' +
            EncodingUtil.urlEncode(captureId, 'UTF-8') + '/refund'
        );
        request.setMethod(HTTP_POST);
        request.setHeader('Authorization', 'Bearer ' + token);
        request.setHeader('Content-Type', 'application/json');
        request.setHeader('PayPal-Request-Id', idempotencyKey(
            new List<String>{
                'refund', captureId, String.valueOf(amount), String.valueOf(currencyCode),
                String.isBlank(refundScope) ? '' : refundScope
            }
        ));
        request.setTimeout(CALLOUT_TIMEOUT_MS);
        request.setBody(JSON.serialize(body));

        HttpResponse response;
        try {
            response = new Http().send(request);
        } catch (System.CalloutException e) {
            out.success = false;
            out.errorMessage = 'Could not reach PayPal: ' + e.getMessage();
            return out;
        }

        Map<String, Object> payload = asMap(parse(response.getBody()));
        if (response.getStatusCode() != 200 && response.getStatusCode() != 201) {
            out.success = false;
            out.errorMessage = errorMessageFrom(payload, response);
            return out;
        }
        String status = (payload == null) ? null : text(payload.get('status'));
        out.transactionToken = (payload == null) ? null : text(payload.get('id'));
        out.responseCode = status;
        out.success = 'COMPLETED'.equalsIgnoreCase(status) || 'PENDING'.equalsIgnoreCase(status);
        if (!out.success) {
            out.errorMessage = errorMessageFrom(payload, response);
        }
        return out;
    }

    // ------------------------------------------------------------------ connection probe

    /** A pass means the Client ID/Secret actually trade for a token - the same bar Stripe's ping holds to. */
    public static PayForceGatewayService.AuthResult ping(Gateway_Connection__c gateway) {
        PayForceGatewayService.AuthResult out = new PayForceGatewayService.AuthResult();
        try {
            accessToken(gateway);
            out.success = true;
            out.responseCode = 'OK';
        } catch (PayPalException e) {
            out.success = false;
            out.errorMessage = e.getMessage();
        }
        return out;
    }

    // ------------------------------------------------------------------ webhook verification

    /**
     * Asks PayPal whether a delivery's transmission headers and body are genuine. See
     * PayForcePayPalWebhookVerifier for why this is the check used instead of a locally computed
     * signature.
     */
    public static VerificationResult verifyWebhookSignature(
        Gateway_Connection__c gateway, String transmissionId, String transmissionTime,
        String certUrl, String authAlgo, String transmissionSig, Object webhookEvent
    ) {
        VerificationResult out = new VerificationResult();
        if (String.isBlank(gateway.PayPal_Webhook_Id__c)) {
            out.verified = false;
            out.errorMessage = 'This PayPal connection has no Webhook ID saved, so a delivery cannot be verified.';
            return out;
        }

        String namedCredential = requireNamedCredential(gateway);
        String token;
        try {
            token = accessToken(gateway);
        } catch (PayPalException e) {
            out.verified = false;
            out.errorMessage = e.getMessage();
            return out;
        }

        Map<String, Object> body = new Map<String, Object>{
            'transmission_id' => transmissionId,
            'transmission_time' => transmissionTime,
            'cert_url' => certUrl,
            'auth_algo' => authAlgo,
            'transmission_sig' => transmissionSig,
            'webhook_id' => gateway.PayPal_Webhook_Id__c,
            'webhook_event' => webhookEvent
        };

        HttpRequest request = new HttpRequest();
        request.setEndpoint(CALLOUT_PREFIX + namedCredential + VERIFY_WEBHOOK_PATH);
        request.setMethod(HTTP_POST);
        request.setHeader('Authorization', 'Bearer ' + token);
        request.setHeader('Content-Type', 'application/json');
        request.setTimeout(CALLOUT_TIMEOUT_MS);
        request.setBody(JSON.serialize(body));

        HttpResponse response;
        try {
            response = new Http().send(request);
        } catch (System.CalloutException e) {
            out.verified = false;
            out.errorMessage = 'Could not reach PayPal to verify this delivery: ' + e.getMessage();
            return out;
        }
        if (response.getStatusCode() != 200) {
            out.verified = false;
            out.errorMessage = 'PayPal returned HTTP ' + response.getStatusCode() + ' verifying this delivery.';
            return out;
        }
        Map<String, Object> payload = asMap(parse(response.getBody()));
        String status = (payload == null) ? null : text(payload.get('verification_status'));
        out.verified = 'SUCCESS'.equalsIgnoreCase(status);
        if (!out.verified) {
            out.errorMessage = 'PayPal reported verification_status ' + status + '.';
        }
        return out;
    }

    // ------------------------------------------------------------------ helpers

    private static String requireNamedCredential(Gateway_Connection__c gateway) {
        String namedCredential = gateway.Named_Credential_API_Name__c;
        if (String.isBlank(namedCredential)) {
            throw new PayPalException('The active PayPal connection has no Named Credential configured.');
        }
        return namedCredential;
    }

    /** The "approve" link PayPal hands back among an order's HATEOAS links - where the payer goes next. */
    private static String approveLinkFrom(Map<String, Object> payload) {
        Object rawLinks = payload.get('links');
        if (!(rawLinks instanceof List<Object>)) {
            return null;
        }
        for (Object rawLink : (List<Object>) rawLinks) {
            Map<String, Object> link = asMap(rawLink);
            if (link != null && 'approve'.equalsIgnoreCase(text(link.get('rel')))) {
                return text(link.get('href'));
            }
        }
        return null;
    }

    /** The "payer-action" link PayPal hands back when a card order needs a 3-D Secure challenge. */
    private static String payerActionLinkFrom(Map<String, Object> payload) {
        Object rawLinks = payload.get('links');
        if (!(rawLinks instanceof List<Object>)) {
            return null;
        }
        for (Object rawLink : (List<Object>) rawLinks) {
            Map<String, Object> link = asMap(rawLink);
            if (link != null && 'payer-action'.equalsIgnoreCase(text(link.get('rel')))) {
                return text(link.get('href'));
            }
        }
        return null;
    }

    /** purchase_units[0].payments.captures[0] - the one capture this app ever creates per order. */
    private static Map<String, Object> firstCaptureFrom(Map<String, Object> payload) {
        Object rawUnits = payload.get('purchase_units');
        if (!(rawUnits instanceof List<Object>) || ((List<Object>) rawUnits).isEmpty()) {
            return null;
        }
        Map<String, Object> unit = asMap(((List<Object>) rawUnits)[0]);
        Map<String, Object> payments = (unit == null) ? null : asMap(unit.get('payments'));
        Object rawCaptures = (payments == null) ? null : payments.get('captures');
        if (!(rawCaptures instanceof List<Object>) || ((List<Object>) rawCaptures).isEmpty()) {
            return null;
        }
        return asMap(((List<Object>) rawCaptures)[0]);
    }

    /** PayPal's error shape: {name, message, details:[{issue, description}]}. Falls back to the raw body. */
    private static String errorMessageFrom(Map<String, Object> payload, HttpResponse response) {
        if (payload != null) {
            Object rawDetails = payload.get('details');
            if (rawDetails instanceof List<Object> && !((List<Object>) rawDetails).isEmpty()) {
                Map<String, Object> firstDetail = asMap(((List<Object>) rawDetails)[0]);
                String description = (firstDetail == null) ? null : text(firstDetail.get('description'));
                if (String.isNotBlank(description)) {
                    return description;
                }
            }
            String message = text(payload.get('message'));
            if (String.isNotBlank(message)) {
                return message;
            }
        }
        String rawBody = response.getBody();
        return String.isBlank(rawBody)
            ? ('PayPal returned HTTP ' + response.getStatusCode() + ' with no response body.')
            : rawBody;
    }

    private static String idempotencyKey(List<String> parts) {
        String joined = String.join(parts, '|');
        Blob digest = Crypto.generateDigest('SHA-256', Blob.valueOf(joined));
        return EncodingUtil.convertToHex(digest);
    }

    private static Object parse(String body) {
        if (String.isBlank(body)) {
            return null;
        }
        try {
            return JSON.deserializeUntyped(body);
        } catch (Exception e) {
            return null;
        }
    }

    private static Map<String, Object> asMap(Object value) {
        return (value instanceof Map<String, Object>) ? (Map<String, Object>) value : null;
    }

    private static String text(Object value) {
        return (value == null) ? null : String.valueOf(value);
    }
}
