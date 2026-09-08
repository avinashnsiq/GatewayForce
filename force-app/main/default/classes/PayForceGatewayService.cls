/**
 * PayForceGatewayService
 * ----------------------
 * The only class in GatewayForce that talks to a payment gateway.
 *
 * Responsibilities
 *   1. resolveActiveGateway - find the one Gateway_Connection__c a merchant is allowed to transact on.
 *   2. authorize            - place a hold on funds against an opaque payment method token.
 *   3. capture              - settle a previously authorised transaction.
 *
 * SECURITY POSTURE (non-negotiable, enforced by PayForceGatewayServiceTest)
 *   - No card number, no expiry, no CVV/CVC and no gateway secret is ever accepted by this class,
 *     placed in a request body, written to a field, or sent to the debug log. The ONLY instrument
 *     identifier that travels is the opaque paymentMethodToken minted by the gateway's own hosted
 *     fields, plus the opaque transactionToken the gateway hands back.
 *   - Every callout addresses a Named Credential - `callout:<Named_Credential_API_Name__c>` - so the
 *     credential lives in platform-managed storage and is injected by the runtime. This class never
 *     builds an endpoint from a literal host and never sets an Authorization header itself.
 *   - Anything coming back from the gateway is treated as untrusted. Response text that is copied
 *     into an AuthResult is scrubbed of PAN-length digit runs before it leaves this class, so a
 *     careless gateway echo can never be persisted onto Payment__c.Gateway_Error_Message__c.
 *
 * BULK POSTURE
 *   resolveActiveGateway issues exactly one SOQL query and no DML. authorize and capture issue one
 *   HTTP callout each. Nothing in this class queries, updates or calls out from inside a loop.
 *   Salesforce caps a transaction at 100 callouts, so a caller processing many payments must batch
 *   them across transactions rather than looping over authorize().
 *
 * Field API names were read from objects/Gateway_Connection__c/fields/ and objects/Payment__c/fields/.
 * The truncation limits below mirror the deployed lengths on Payment__c so that a downstream insert
 * of an AuthResult can never fail on a STRING_TOO_LONG error.
 *
 * SHARING
 *   Declared `inherited sharing`, not `with sharing`. The only guest-facing caller is
 *   PayForceCheckoutController, which runs `without sharing` because an unauthenticated payer on an
 *   Experience Cloud site has Private access to every custom object and is authorised by the opaque
 *   link token instead of by record sharing. Under `with sharing` the resolveActiveGateway query
 *   would return zero rows for that payer and every guest checkout would fail with
 *   "No active gateway connection is configured for this merchant." `inherited sharing` keeps the
 *   caller's context: unrestricted on the token-gated guest path, and sharing-enforced for every
 *   authenticated caller, which is what an admin-context caller should get.
 */
public inherited sharing class PayForceGatewayService {
    // ------------------------------------------------------------------ contract types

    /** Thrown when the platform cannot even attempt a gateway request. A gateway *decline* is not an
     *  exception - that comes back as an AuthResult with success false. */
    public class GatewayException extends Exception {
    }

    /** The single shape every gateway operation returns. Exposed to LWC through the checkout controller. */
    public class AuthResult {
        @AuraEnabled
        public Boolean success;
        @AuraEnabled
        public String transactionToken;
        @AuraEnabled
        public String responseCode;
        @AuraEnabled
        public String errorMessage;
    }

    // ------------------------------------------------------------------ messages

    /** Exact contract wording. Do not reword - the checkout layer and its tests assert on it. */
    private static final String NO_ACTIVE_GATEWAY_MESSAGE = 'No active gateway connection is configured for this merchant.';

    private static final String NO_NAMED_CREDENTIAL_MESSAGE = 'The active gateway connection has no Named Credential configured, so no callout can be made.';

    private static final String BAD_NAMED_CREDENTIAL_MESSAGE = 'The gateway connection must name a Named Credential, not a URL, a path or a query string.';

    private static final String AMOUNT_REQUIRED_MESSAGE = 'A payment amount greater than zero is required for a gateway request.';

    private static final String PAYMENT_METHOD_TOKEN_REQUIRED_MESSAGE = 'An opaque payment method token is required to authorize a payment.';

    private static final String TRANSACTION_TOKEN_REQUIRED_MESSAGE = 'A gateway transaction token is required to capture a payment.';

    // ------------------------------------------------------------------ callout shape

    private static final String CALLOUT_PREFIX = 'callout:';
    private static final String AUTHORIZE_PATH = '/v1/payments/authorize';
    private static final String CAPTURE_PATH = '/v1/payments/capture';
    private static final String HTTP_POST = 'POST';
    private static final Integer CALLOUT_TIMEOUT_MS = 60000;
    private static final String CALLOUT_ERROR_CODE = 'CALLOUT_ERROR';
    private static final String DEFAULT_CURRENCY_CODE = 'USD';

    /** Deployed field lengths on Payment__c. */
    private static final Integer TRANSACTION_TOKEN_MAX_LENGTH = 255; // Gateway_Transaction_Token__c
    private static final Integer RESPONSE_CODE_MAX_LENGTH = 50; // Gateway_Response_Code__c
    private static final Integer ERROR_MESSAGE_MAX_LENGTH = 32768; // Gateway_Error_Message__c

    /** Twelve to nineteen consecutive digits is the shape of a PAN. Never let one through. */
    private static final Pattern PAN_SHAPED_DIGIT_RUN = Pattern.compile('[0-9]{12,19}');

    /**
     * A Named Credential developer name: letters, digits and underscores, nothing else. The field
     * behind it is admin-editable Text(255), and it is concatenated straight into the endpoint, so
     * anything carrying a scheme, a host, a path or a query string - the shape an inline key would
     * arrive in - is refused rather than sent.
     */
    private static final Pattern NAMED_CREDENTIAL_NAME = Pattern.compile('^[A-Za-z][A-Za-z0-9_]*$');
    private static final String REDACTED = '[redacted]';

    // ------------------------------------------------------------------ response vocabulary
    // Gateways disagree about field names, so each candidate list is searched in priority order
    // against a lower-cased copy of the parsed payload. All entries are lower case.

    private static final List<String> TRANSACTION_TOKEN_KEYS = new List<String>{
        'transactiontoken',
        'transaction_token',
        'gatewaytransactiontoken',
        'transactionid',
        'transaction_id',
        'chargeid',
        'charge_id',
        'paymentintentid',
        'payment_intent_id',
        'token',
        'id'
    };

    private static final List<String> RESPONSE_CODE_KEYS = new List<String>{
        'responsecode',
        'response_code',
        'resultcode',
        'result_code',
        'code',
        'status',
        'result',
        'outcome'
    };

    private static final List<String> ERROR_MESSAGE_KEYS = new List<String>{
        'errormessage',
        'error_message',
        'failurereason',
        'failure_reason',
        'declinereason',
        'decline_reason',
        'message',
        'error',
        'detail'
    };

    private static final List<String> SUCCESS_FLAG_KEYS = new List<String>{
        'success',
        'approved',
        'authorized',
        'authorised',
        'captured',
        'paid'
    };

    /** A 2xx carrying one of these as its result code is still a decline, not an authorisation. */
    private static final Set<String> DECLINE_CODES = new Set<String>{
        'declined',
        'decline',
        'denied',
        'rejected',
        'failed',
        'failure',
        'error',
        'canceled',
        'cancelled',
        'voided',
        'do_not_honor',
        'insufficient_funds',
        'expired_card',
        'incorrect_number',
        'processing_error'
    };

    // ------------------------------------------------------------------ gateway resolution

    /**
     * Returns the single Gateway_Connection__c a merchant may transact on.
     *
     * One SOQL query, LIMIT 1, filtered on Is_Active__c. The GatewayConnectionTriggerHandler
     * guarantees at most one active connection per merchant; the ORDER BY only makes the result
     * deterministic if that guardrail is ever bypassed by a data load.
     *
     * @throws GatewayException when the merchant has no active connection.
     */
    public static Gateway_Connection__c resolveActiveGateway(Id merchantId) {
        if (merchantId == null) {
            throw new GatewayException(NO_ACTIVE_GATEWAY_MESSAGE);
        }

        List<Gateway_Connection__c> connections = [
            SELECT
                Id,
                Name,
                Merchant__c,
                Gateway_Name__c,
                Environment__c,
                Named_Credential_API_Name__c,
                Connection_Status__c,
                Is_Active__c,
                Is_Default__c,
                Routing_Priority__c
            FROM Gateway_Connection__c
            WHERE Merchant__c = :merchantId AND Is_Active__c = TRUE
            ORDER BY Is_Default__c DESC, Routing_Priority__c ASC NULLS LAST, LastModifiedDate DESC
            LIMIT 1
        ];

        if (connections.isEmpty()) {
            throw new GatewayException(NO_ACTIVE_GATEWAY_MESSAGE);
        }
        return connections[0];
    }

    // ------------------------------------------------------------------ authorize

    /**
     * Places a hold on funds. Only the opaque paymentMethodToken identifies the instrument.
     *
     * @throws GatewayException when the arguments cannot form a legal request, or when the merchant
     *         has no active gateway connection. A gateway decline returns success false instead.
     */
    public static AuthResult authorize(Id merchantId, Decimal amount, String currencyCode, String paymentMethodToken) {
        return authorize(merchantId, amount, currencyCode, paymentMethodToken, null);
    }

    /**
     * As authorize above, told what makes this charge distinct.
     *
     * See PayForceStripeAdapter.authorize for why an unscoped key is dangerous: two unrelated
     * payments of the same amount on the same instrument would share an idempotency key, and the
     * second would be answered with the first payment's intent rather than being charged.
     */
    public static AuthResult authorize(Id merchantId, Decimal amount, String currencyCode,
                                       String paymentMethodToken, String idempotencyScope) {
        requirePositiveAmount(amount);
        if (String.isBlank(paymentMethodToken)) {
            throw new GatewayException(PAYMENT_METHOD_TOKEN_REQUIRED_MESSAGE);
        }

        Gateway_Connection__c gateway = resolveActiveGateway(merchantId);
        String namedCredential = namedCredentialFor(gateway);
        Decimal normalisedAmount = normaliseAmount(amount);
        String resolvedCurrency = normaliseCurrencyCode(currencyCode);
        String instrumentToken = paymentMethodToken.trim();

        if (isStripe(gateway)) {
            return PayForceStripeAdapter.authorize(
                namedCredential, normalisedAmount, resolvedCurrency, instrumentToken, idempotencyScope
            );
        }

        JSONGenerator payload = JSON.createGenerator(false);
        payload.writeStartObject();
        payload.writeStringField('intent', 'authorize');
        payload.writeNumberField('amount', normalisedAmount);
        payload.writeStringField('currency', resolvedCurrency);
        payload.writeStringField('paymentMethodToken', instrumentToken);
        payload.writeBooleanField('autoCapture', false);
        payload.writeEndObject();

        return send(
            CALLOUT_PREFIX + namedCredential + AUTHORIZE_PATH,
            payload.getAsString(),
            idempotencyKey(
                new List<String>{
                    String.valueOf(merchantId),
                    AUTHORIZE_PATH,
                    instrumentToken,
                    resolvedCurrency,
                    String.valueOf(normalisedAmount)
                }
            )
        );
    }

    // ------------------------------------------------------------------ capture

    /**
     * Settles a transaction previously held by authorize(). The gateway is addressed with the opaque
     * transactionToken it minted - the payment method token is not replayed here.
     *
     * @throws GatewayException when the arguments cannot form a legal request, or when the merchant
     *         has no active gateway connection.
     */
    public static AuthResult capture(Id merchantId, String transactionToken, Decimal amount) {
        return capture(merchantId, transactionToken, amount, null);
    }

    /**
     * Capture, told which currency the amount is in.
     *
     * The generic dialect does not care, but Stripe bills in minor units and the divisor depends on
     * the currency: 12.34 USD is 1234 while 1234 JPY is 1234. Callers that know the currency should
     * say so; the three-argument form falls back to the service default.
     */
    public static AuthResult capture(Id merchantId, String transactionToken, Decimal amount, String currencyCode) {
        requirePositiveAmount(amount);
        if (String.isBlank(transactionToken)) {
            throw new GatewayException(TRANSACTION_TOKEN_REQUIRED_MESSAGE);
        }

        Gateway_Connection__c gateway = resolveActiveGateway(merchantId);
        String namedCredential = namedCredentialFor(gateway);
        Decimal normalisedAmount = normaliseAmount(amount);
        String heldToken = transactionToken.trim();

        if (isStripe(gateway)) {
            return PayForceStripeAdapter.capture(
                namedCredential, heldToken, normalisedAmount, normaliseCurrencyCode(currencyCode)
            );
        }

        JSONGenerator payload = JSON.createGenerator(false);
        payload.writeStartObject();
        payload.writeStringField('intent', 'capture');
        payload.writeStringField('transactionToken', heldToken);
        payload.writeNumberField('amount', normalisedAmount);
        payload.writeEndObject();

        return send(
            CALLOUT_PREFIX + namedCredential + CAPTURE_PATH,
            payload.getAsString(),
            idempotencyKey(
                new List<String>{ String.valueOf(merchantId), CAPTURE_PATH, heldToken, String.valueOf(normalisedAmount) }
            )
        );
    }

    // ------------------------------------------------------------------ refund

    /**
     * Returns money for a captured transaction.
     *
     * Only Stripe is wired for this. The generic dialect has no agreed refund contract, so rather
     * than invent one and have it silently do nothing, an unsupported gateway says so plainly.
     */
    public static AuthResult refund(Id merchantId, String transactionToken, Decimal amount, String currencyCode) {
        requirePositiveAmount(amount);
        if (String.isBlank(transactionToken)) {
            throw new GatewayException(TRANSACTION_TOKEN_REQUIRED_MESSAGE);
        }

        Gateway_Connection__c gateway = resolveActiveGateway(merchantId);
        String namedCredential = namedCredentialFor(gateway);

        if (!isStripe(gateway)) {
            throw new GatewayException(
                'Refunds through GatewayForce are only wired for Stripe. This merchant is on ' +
                gateway.Gateway_Name__c + '.'
            );
        }
        return PayForceStripeAdapter.refund(
            namedCredential, transactionToken.trim(), normaliseAmount(amount), normaliseCurrencyCode(currencyCode)
        );
    }

    // ------------------------------------------------------------------ connection probe

    /**
     * Asks the gateway to confirm the stored key works. For Stripe this is a real authenticated
     * call, so a pass means the key reached Stripe and Stripe accepted it.
     */
    public static AuthResult ping(Id merchantId) {
        Gateway_Connection__c gateway = resolveActiveGateway(merchantId);
        return pingConnection(gateway);
    }

    /** As ping(Id), for a connection the caller has already resolved. */
    public static AuthResult pingConnection(Gateway_Connection__c gateway) {
        String namedCredential = namedCredentialFor(gateway);
        if (!isStripe(gateway)) {
            AuthResult unsupported = new AuthResult();
            unsupported.success = false;
            unsupported.responseCode = 'UNSUPPORTED';
            unsupported.errorMessage =
                'A live connection test is only wired for Stripe. ' + gateway.Gateway_Name__c +
                ' is saved but cannot be verified from here yet.';
            return unsupported;
        }
        return PayForceStripeAdapter.ping(namedCredential);
    }

    private static Boolean isStripe(Gateway_Connection__c gateway) {
        return gateway != null && PayForceStripeAdapter.GATEWAY_NAME.equalsIgnoreCase(gateway.Gateway_Name__c);
    }

    // ------------------------------------------------------------------ transport

    /**
     * Sends one request and interprets one response. The body is never logged - it carries the
     * opaque instrument token, and an audit trail has no business holding it.
     */
    private static AuthResult send(String endpoint, String body, String idempotencyKey) {
        HttpRequest request = new HttpRequest();
        request.setEndpoint(endpoint);
        request.setMethod(HTTP_POST);
        request.setHeader('Content-Type', 'application/json;charset=UTF-8');
        request.setHeader('Accept', 'application/json');
        // Safe to retransmit: a deterministic digest, so a retry of the same logical payment is
        // recognised by the gateway instead of double charging. No Authorization header is set here -
        // the Named Credential supplies it.
        request.setHeader('Idempotency-Key', idempotencyKey);
        request.setTimeout(CALLOUT_TIMEOUT_MS);
        request.setBody(body);

        try {
            return interpret(new Http().send(request));
        } catch (System.CalloutException e) {
            // The gateway was unreachable, timed out, or the Named Credential could not be resolved.
            // Report it as a failed attempt so the caller can record a Failed payment rather than
            // losing the transaction to an unhandled exception.
            AuthResult result = new AuthResult();
            result.success = false;
            result.responseCode = CALLOUT_ERROR_CODE;
            result.errorMessage = truncate(redactPanShapedRuns(e.getMessage()), ERROR_MESSAGE_MAX_LENGTH);
            return result;
        }
    }

    /**
     * Turns an HttpResponse into an AuthResult.
     *
     * Non-2xx: success false, the HTTP status as the response code, and the response body - scrubbed
     * and trimmed to the deployed field length - as the error message, exactly as the contract requires.
     * 2xx: the payload is parsed and read defensively, because a 200 can still carry a decline.
     */
    private static AuthResult interpret(HttpResponse response) {
        Integer statusCode = response.getStatusCode();
        String body = (response.getBody() == null) ? '' : response.getBody();

        AuthResult result = new AuthResult();
        result.success = false;
        result.responseCode = truncate(String.valueOf(statusCode), RESPONSE_CODE_MAX_LENGTH);

        if (statusCode < 200 || statusCode >= 300) {
            result.errorMessage = String.isBlank(body)
                ? 'The gateway returned HTTP ' + statusCode + ' with no response body.'
                : truncate(redactPanShapedRuns(body), ERROR_MESSAGE_MAX_LENGTH);
            return result;
        }

        if (String.isBlank(body)) {
            // A 204-style acknowledgement. Nothing to parse, nothing declined.
            result.success = true;
            return result;
        }

        Map<String, Object> payload = asJsonObject(body);
        if (payload == null) {
            // A 2xx whose body is not a JSON object is not an authorisation this platform will trust.
            result.errorMessage = truncate(redactPanShapedRuns(body), ERROR_MESSAGE_MAX_LENGTH);
            return result;
        }

        result.transactionToken = truncate(
            firstStringValue(payload, TRANSACTION_TOKEN_KEYS),
            TRANSACTION_TOKEN_MAX_LENGTH
        );

        String declaredCode = firstStringValue(payload, RESPONSE_CODE_KEYS);
        if (String.isNotBlank(declaredCode)) {
            result.responseCode = truncate(declaredCode, RESPONSE_CODE_MAX_LENGTH);
        }

        Boolean declaredSuccess = firstBooleanValue(payload, SUCCESS_FLAG_KEYS);
        Boolean declined = String.isNotBlank(declaredCode) && DECLINE_CODES.contains(declaredCode.toLowerCase());
        result.success = (declaredSuccess == null) ? !declined : (declaredSuccess && !declined);

        if (!result.success) {
            String reason = firstStringValue(payload, ERROR_MESSAGE_KEYS);
            result.errorMessage = truncate(
                redactPanShapedRuns(String.isBlank(reason) ? body : reason),
                ERROR_MESSAGE_MAX_LENGTH
            );
        }
        return result;
    }

    // ------------------------------------------------------------------ payload reading

    /** Parses a body into a key-lowered map, or returns null when it is not a JSON object. */
    private static Map<String, Object> asJsonObject(String body) {
        try {
            Object parsed = JSON.deserializeUntyped(body);
            if (parsed instanceof Map<String, Object>) {
                return lowerCaseKeys((Map<String, Object>) parsed);
            }
        } catch (Exception e) {
            // An unreadable body is reported back to the caller, never rethrown at it.
            System.debug(LoggingLevel.WARN, 'PayForceGatewayService could not parse the gateway response as JSON.');
        }
        return null;
    }

    private static Map<String, Object> lowerCaseKeys(Map<String, Object> source) {
        Map<String, Object> lowered = new Map<String, Object>();
        for (String key : source.keySet()) {
            lowered.put(key.toLowerCase(), source.get(key));
        }
        return lowered;
    }

    /** First non-blank scalar found for the candidate keys, descending one level into nested objects. */
    private static String firstStringValue(Map<String, Object> payload, List<String> candidateKeys) {
        for (String key : candidateKeys) {
            Object value = payload.get(key);
            if (value == null) {
                continue;
            }
            if (value instanceof Map<String, Object>) {
                String nested = firstStringValue(lowerCaseKeys((Map<String, Object>) value), candidateKeys);
                if (String.isNotBlank(nested)) {
                    return nested;
                }
                continue;
            }
            if (value instanceof List<Object>) {
                continue;
            }
            String text = String.valueOf(value).trim();
            if (String.isNotBlank(text)) {
                return text;
            }
        }
        return null;
    }

    /** First boolean found for the candidate keys, accepting the string forms too. Null when absent. */
    private static Boolean firstBooleanValue(Map<String, Object> payload, List<String> candidateKeys) {
        for (String key : candidateKeys) {
            Object value = payload.get(key);
            if (value == null) {
                continue;
            }
            if (value instanceof Boolean) {
                return (Boolean) value;
            }
            String text = String.valueOf(value).trim().toLowerCase();
            if (text == 'true') {
                return true;
            }
            if (text == 'false') {
                return false;
            }
        }
        return null;
    }

    // ------------------------------------------------------------------ guards and helpers

    private static void requirePositiveAmount(Decimal amount) {
        if (amount == null || amount <= 0) {
            throw new GatewayException(AMOUNT_REQUIRED_MESSAGE);
        }
    }

    /**
     * The Named Credential API name is the whole security model of this class: without it there is no
     * legal way to reach a gateway, and an endpoint must never be assembled from a literal host and
     * an inline key instead.
     */
    private static String namedCredentialFor(Gateway_Connection__c gateway) {
        String namedCredential = (gateway == null) ? null : gateway.Named_Credential_API_Name__c;
        if (String.isBlank(namedCredential)) {
            throw new GatewayException(NO_NAMED_CREDENTIAL_MESSAGE);
        }
        String trimmed = namedCredential.trim();
        if (!NAMED_CREDENTIAL_NAME.matcher(trimmed).matches()) {
            throw new GatewayException(BAD_NAMED_CREDENTIAL_MESSAGE);
        }
        return trimmed;
    }

    private static Decimal normaliseAmount(Decimal amount) {
        return amount.setScale(2, System.RoundingMode.HALF_UP);
    }

    private static String normaliseCurrencyCode(String currencyCode) {
        return String.isBlank(currencyCode) ? DEFAULT_CURRENCY_CODE : currencyCode.trim().toUpperCase();
    }

    /**
     * A one-way SHA-256 digest of the request identity. Deterministic, so a retry of the same logical
     * payment reuses the key and the gateway can deduplicate it; irreversible, so nothing the digest
     * was built from is recoverable from the header.
     */
    private static String idempotencyKey(List<String> parts) {
        Blob digest = Crypto.generateDigest('SHA-256', Blob.valueOf(String.join(parts, '|')));
        return EncodingUtil.convertToHex(digest);
    }

    /**
     * Masks any PAN-shaped digit run before gateway text is handed back to a caller that will persist
     * it. A compliant gateway never echoes a card number; this class does not rely on that.
     */
    private static String redactPanShapedRuns(String value) {
        if (String.isBlank(value)) {
            return value;
        }
        return PAN_SHAPED_DIGIT_RUN.matcher(value).replaceAll(REDACTED);
    }

    private static String truncate(String value, Integer maxLength) {
        if (value == null) {
            return null;
        }
        return (value.length() > maxLength) ? value.substring(0, maxLength) : value;
    }
}