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
 *   Declared `without sharing` (replacing `inherited sharing`) because Guest-facing callers
 *   (PayForceCheckoutControllerGuest, PayForceCheckoutController, PayForceWebhookResourceGuest) run as
 *   an unauthenticated Experience Cloud Guest / Community user with Private access to
 *   Gateway_Connection__c. Under `with sharing` the resolveActiveGateway query would return zero
 *   rows for those callers and every guest checkout or webhook would fail with
 *   "No active gateway connection is configured for this merchant." Access is gated by the callers'
 *   validated link token or webhook signature verification.
 */
public without sharing class PayForceGatewayService {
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
        /** The Payment__c this outcome was recorded against, set once persistOutcome has inserted it. */
        @AuraEnabled
        public Id paymentId;
        /**
         * Why the automatic capture that follows a checkout did not take the money, or null when it
         * did or was never tried. The authorisation still stands; an operator captures it by hand.
         */
        @AuraEnabled
        public String autoCaptureError;
        /**
         * Where the payer must go to finish this payment, set only when the gateway has accepted an
         * instrument but needs something completed on its own page first - ACH microdeposit
         * verification, so far the only case (see PayForceCheckoutController.pendingVerification).
         * Null for every other outcome, and the page proceeds exactly as it always has.
         */
        @AuraEnabled
        public String redirectUrl;
        /**
         * What the payer actually paid with, in Payment__c.Payment_Method_Type__c's own vocabulary, when the
         * gateway reports it after the fact (Razorpay's window offers cards, UPI, netbanking and wallets and
         * only says which was used once the payment exists). Null otherwise. Server-side only - not sent to the page.
         */
        public String paymentMethodLabel;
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

    // ------------------------------------------------------------------ Authorize.Net

    /** Public so PayForceAutoCapture can recognise this gateway without a string literal of its own. */
    public static final String AUTHORIZE_NET_GATEWAY_NAME = 'Authorize.Net';
    /** Public for the same reason. PayForcePayPalAdapter.GATEWAY_NAME is the same string. */
    public static final String PAYPAL_GATEWAY_NAME = 'PayPal';
    private static final String AUTHORIZE_NET_PATH = '/xml/v1/request.api';
    private static final String AUTHORIZE_NET_AUTH_ONLY = 'authOnlyTransaction';
    private static final String AUTHORIZE_NET_PRIOR_AUTH_CAPTURE = 'priorAuthCaptureTransaction';
    /**
     * A one-step debit: authorise and take in the same call. The only type an eCheck supports - a bank
     * debit has no held-but-not-taken state, so authOnlyTransaction / priorAuthCaptureTransaction
     * (a card's two steps) do not apply to it. See authorizeBank.
     */
    private static final String AUTHORIZE_NET_AUTH_CAPTURE = 'authCaptureTransaction';
    /** Authorize.Net's order.description limit. */
    private static final Integer AUTHORIZE_NET_DESCRIPTION_MAX_LENGTH = 255;
    /** The one shape AcceptUI/Accept.js ever hands back for an in-app (non-hosted-form) tokenize. */
    private static final String AUTHORIZE_NET_OPAQUE_DESCRIPTOR = 'COMMON.ACCEPT.INAPP.PAYMENT';
    /** transactionResponse.responseCode: 1 Approved, 2 Declined, 3 Error, 4 Held for Review. */
    private static final String AUTHORIZE_NET_APPROVED = '1';
    private static final String CREDENTIALS_MISSING_MESSAGE =
        'This Authorize.Net connection has no API Login ID / Transaction Key saved yet. ' +
        'Save them in Config Hub, Keys & Secrets, before taking a payment.';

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
                /*
                 * The PUBLIC half of the key pair, needed by the checkout page so Stripe.js can
                 * mount its card fields in our own layout. Selected here rather than re-queried by
                 * the checkout controllers, so both audiences resolve a gateway exactly one way.
                 * The secret key is not here and never is - it stays in the Named Credential.
                 */
                Publishable_Key__c,
                Connection_Status__c,
                Is_Active__c,
                Is_Default__c,
                Routing_Priority__c,
                /*
                 * Authorize.Net only - see that field's own description for why these two are read
                 * directly rather than resolved through the Named Credential the way every other
                 * gateway's secret is. Blank for every other gateway and never referenced for one.
                 */
                Authorize_Net_Api_Login_Id__c,
                Authorize_Net_Transaction_Key__c,
                /*
                 * PayPal only - same reasoning, see PayPal_Client_Id__c's own field description:
                 * its OAuth2 token call needs both together, which a Named Credential cannot supply
                 * to Apex any more than Authorize.Net's body auth can. Blank for every other gateway.
                 */
                PayPal_Client_Id__c,
                PayPal_Client_Secret__c,
                /*
                 * Braintree only - same reasoning again, see Braintree_Private_Key__c's field
                 * description: its Basic Authorization header is built in Apex from the key pair. The
                 * Public Key half is Publishable_Key__c, selected above. Blank for every other gateway
                 * and never referenced for one.
                 */
                Braintree_Private_Key__c,
                /*
                 * Razorpay only - its Basic Authorization header is built in Apex from the Key ID
                 * (Publishable_Key__c, selected above) and this Key Secret. Blank for every other gateway.
                 */
                Razorpay_Key_Secret__c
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

        if (isAuthorizeNet(gateway)) {
            return authorizeNetTransaction(
                gateway, AUTHORIZE_NET_AUTH_ONLY, normalisedAmount, resolvedCurrency, instrumentToken, null
            );
        }

        if (isBraintree(gateway)) {
            return PayForceBraintreeAdapter.authorize(gateway, instrumentToken, normalisedAmount, resolvedCurrency);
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

    // ------------------------------------------------------------------ bank debit (eCheck)

    /**
     * Debits a US bank account through Authorize.Net's eCheck, using an opaque token from Accept.js.
     *
     * NOT authorize() FOLLOWED BY capture(). A card can be held and taken later; a bank debit cannot.
     * eCheck has no authorised-but-not-taken state, so this is a single authCaptureTransaction, and a
     * successful answer means the debit was ACCEPTED FOR PROCESSING, not that the money has arrived:
     * it settles in a few business days and can still be returned (insufficient funds, closed account)
     * after that. Callers must therefore not treat success as Captured, and must not run
     * PayForceAutoCapture against it - priorAuthCaptureTransaction on an eCheck is refused.
     *
     * The bank account is a token here, like a card: Accept.js turns bankData into the same kind of
     * opaqueData, so no routing or account number is ever accepted by this class or sent from Apex.
     *
     * @param bankName what the payer typed, or null. Accept.js tokens cannot carry it, so it goes on
     *        the order description, where an operator sees it beside the transaction in Authorize.Net.
     * @throws GatewayException for a merchant with no active connection, one that is not on
     *         Authorize.Net, or arguments that cannot form a legal request.
     */
    public static AuthResult authorizeBank(
        Id merchantId, Decimal amount, String currencyCode, String paymentMethodToken, String bankName
    ) {
        requirePositiveAmount(amount);
        if (String.isBlank(paymentMethodToken)) {
            throw new GatewayException(PAYMENT_METHOD_TOKEN_REQUIRED_MESSAGE);
        }

        Gateway_Connection__c gateway = resolveActiveGateway(merchantId);
        if (isBraintree(gateway)) {
            // Braintree's us-bank-account nonce, charged in one step - see PayForceBraintreeAdapter.charge.
            namedCredentialFor(gateway);
            return PayForceBraintreeAdapter.charge(
                gateway, paymentMethodToken.trim(), normaliseAmount(amount), normaliseCurrencyCode(currencyCode)
            );
        }
        if (!isAuthorizeNet(gateway)) {
            throw new GatewayException(
                'Bank (ACH) payments are only wired for Authorize.Net and Braintree. This merchant is on ' +
                gateway.Gateway_Name__c + '.'
            );
        }
        namedCredentialFor(gateway);

        String description = String.isBlank(bankName)
            ? 'ACH payment'
            : truncate('ACH payment - ' + bankName.trim(), AUTHORIZE_NET_DESCRIPTION_MAX_LENGTH);
        return authorizeNetTransaction(
            gateway, AUTHORIZE_NET_AUTH_CAPTURE, normaliseAmount(amount), normaliseCurrencyCode(currencyCode),
            paymentMethodToken.trim(), null, description
        );
    }

    // ------------------------------------------------------------------ Authorize.Net: what is this transaction now?

    /** What Authorize.Net says about one transaction. See authorizeNetTransactionDetails. */
    public class TransactionDetails {
        /** Authorize.Net knows this transaction id. False for an id it has never issued. */
        public Boolean found = false;
        /** The call itself failed (network, bad credentials): the answer is unknown, not "no". */
        public Boolean unavailable = false;
        public String transactionId;
        /** Authorize.Net's own word: pendingSettlement, settledSuccessfully, returnedItem, declined, ... */
        public String transactionStatus;
        public String transactionType;
        public Decimal amount;
        /** True when the money moved through a bank account (eCheck) rather than a card. */
        public Boolean isBankAccount = false;
        public String errorMessage;
    }

    /**
     * Asks Authorize.Net what a transaction is, right now (getTransactionDetailsRequest).
     *
     * This is how a webhook is verified without a signature. Authorize.Net signs a delivery with a
     * Signature Key, but this platform keeps secrets where Apex cannot read them back, so the HMAC
     * cannot be computed. What can be done instead is what PayForceStripeWebhookVerifier does for
     * Stripe: treat the posted body as a rumour, take only the transaction id from it, and act on
     * what Authorize.Net itself answers. A forged delivery names an id Authorize.Net has never
     * issued, or a real one whose true status is reported here regardless of what the body claimed.
     *
     * Read only, so it is safe to call as often as a delivery arrives.
     *
     * @throws GatewayException when the connection has no Authorize.Net credentials saved.
     */
    public static TransactionDetails authorizeNetTransactionDetails(Gateway_Connection__c gateway, String transactionId) {
        TransactionDetails details = new TransactionDetails();
        details.transactionId = transactionId;

        String loginId = gateway == null ? null : gateway.Authorize_Net_Api_Login_Id__c;
        String transactionKey = gateway == null ? null : gateway.Authorize_Net_Transaction_Key__c;
        if (String.isBlank(loginId) || String.isBlank(transactionKey)) {
            throw new GatewayException(CREDENTIALS_MISSING_MESSAGE);
        }
        if (String.isBlank(transactionId)) {
            details.errorMessage = 'A transaction id is required.';
            return details;
        }

        JSONGenerator payload = JSON.createGenerator(false);
        payload.writeStartObject();
        payload.writeFieldName('getTransactionDetailsRequest');
        payload.writeStartObject();
        payload.writeFieldName('merchantAuthentication');
        payload.writeStartObject();
        payload.writeStringField('name', loginId);
        payload.writeStringField('transactionKey', transactionKey);
        payload.writeEndObject();
        payload.writeStringField('transId', transactionId.trim());
        payload.writeEndObject();
        payload.writeEndObject();

        HttpRequest request = new HttpRequest();
        request.setEndpoint(CALLOUT_PREFIX + namedCredentialFor(gateway) + AUTHORIZE_NET_PATH);
        request.setMethod(HTTP_POST);
        request.setHeader('Content-Type', 'application/json');
        request.setTimeout(CALLOUT_TIMEOUT_MS);
        request.setBody(payload.getAsString());

        HttpResponse response;
        try {
            response = new Http().send(request);
        } catch (System.CalloutException e) {
            details.unavailable = true;
            details.errorMessage = truncate(redactPanShapedRuns(e.getMessage()), ERROR_MESSAGE_MAX_LENGTH);
            return details;
        }
        if (response.getStatusCode() < 200 || response.getStatusCode() >= 300) {
            details.unavailable = true;
            details.errorMessage = 'Authorize.Net returned HTTP ' + response.getStatusCode() + '.';
            return details;
        }

        Map<String, Object> body = parseAuthorizeNetBody(response.getBody());
        if (body == null) {
            details.unavailable = true;
            details.errorMessage = 'Authorize.Net returned a body that could not be read.';
            return details;
        }

        Object messagesValue = body.get('messages');
        Map<String, Object> messages = (messagesValue instanceof Map<String, Object>)
            ? (Map<String, Object>) messagesValue : new Map<String, Object>();
        Object transactionValue = body.get('transaction');
        Boolean ok = 'Ok'.equals(str(messages.get('resultCode')))
            && transactionValue instanceof Map<String, Object>;
        if (!ok) {
            // E00040 is "the record cannot be found": Authorize.Net has never issued this id. Anything
            // else (E00007 bad credentials, E00001 an internal fault) is a failure to ask, not an answer.
            String code = authorizeNetFirstMessageText(messages, 'code');
            if ('E00040'.equals(code)) {
                return details;
            }
            details.unavailable = true;
            details.errorMessage = truncate(redactPanShapedRuns(authorizeNetTopLevelMessage(body)), ERROR_MESSAGE_MAX_LENGTH);
            return details;
        }

        Map<String, Object> txn = (Map<String, Object>) transactionValue;
        details.found = true;
        details.transactionStatus = str(txn.get('transactionStatus'));
        details.transactionType = str(txn.get('transactionType'));
        String settle = str(txn.get('settleAmount'));
        String authorised = str(txn.get('authAmount'));
        String amountText = String.isNotBlank(settle) ? settle : authorised;
        details.amount = String.isBlank(amountText) ? null : Decimal.valueOf(amountText);
        Object paymentValue = txn.get('payment');
        details.isBankAccount = paymentValue instanceof Map<String, Object>
            && ((Map<String, Object>) paymentValue).containsKey('bankAccount');
        return details;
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

        if (isAuthorizeNet(gateway)) {
            return authorizeNetTransaction(
                gateway, AUTHORIZE_NET_PRIOR_AUTH_CAPTURE, normalisedAmount,
                normaliseCurrencyCode(currencyCode), null, heldToken
            );
        }

        if (isBraintree(gateway)) {
            return PayForceBraintreeAdapter.capture(gateway, heldToken);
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

    // ------------------------------------------------------------------ PayPal

    /**
     * Opens a PayPal order for the payer to approve on PayPal's own page - the "redirect or
     * approval" step PayPal's checkout needs in place of an opaque payment method token, since
     * PayPal never hands this app an instrument to hold the way a card or bank account token does.
     *
     * @param linkToken  the Payment_Link__c token this order is being raised for, threaded through
     *                   as PayPal's reference_id purely for an operator inspecting the order later.
     * @param returnUrl  the checkout page's own URL, so approval lands the payer back where they started.
     * @param cancelUrl  same page, for a payer who backs out on PayPal's side instead of approving.
     */
    public static PayForcePayPalAdapter.OrderResult createPayPalOrder(
        Id merchantId, Decimal amount, String currencyCode, String linkToken, String returnUrl, String cancelUrl
    ) {
        return createPayPalOrder(
            merchantId, amount, currencyCode, linkToken, returnUrl, cancelUrl, PayForcePayPalAdapter.CHANNEL_REDIRECT
        );
    }

    /**
     * As createPayPalOrder above, told which of PayForcePayPalAdapter's two order shapes to build -
     * CHANNEL_REDIRECT (PayPal's own approval page) or CHANNEL_CARD (Card Fields, collected on this
     * page). See that adapter method's own header for why the two are genuinely different requests,
     * not a cosmetic variant of one.
     */
    public static PayForcePayPalAdapter.OrderResult createPayPalOrder(
        Id merchantId, Decimal amount, String currencyCode, String linkToken,
        String returnUrl, String cancelUrl, String channel
    ) {
        requirePositiveAmount(amount);
        Gateway_Connection__c gateway = resolveActiveGateway(merchantId);
        if (!isPayPal(gateway)) {
            throw new GatewayException(
                'This checkout is not connected to PayPal. This merchant is on ' + gateway.Gateway_Name__c + '.'
            );
        }
        return PayForcePayPalAdapter.createOrder(
            gateway, normaliseAmount(amount), normaliseCurrencyCode(currencyCode), linkToken, returnUrl, cancelUrl, channel
        );
    }

    /**
     * Takes the money for a PayPal order the payer has just approved. Unlike a card's authorize/
     * capture split, PayPal's own intent=CAPTURE order already asked for the money the moment this
     * runs - there is no held-but-not-yet-taken state to manage separately, the same "capture and
     * take in one call" shape authorizeBank already established for an eCheck.
     */
    public static AuthResult capturePayPalOrder(Id merchantId, String payPalOrderId) {
        if (String.isBlank(payPalOrderId)) {
            throw new GatewayException('A PayPal order id is required to capture a payment.');
        }
        Gateway_Connection__c gateway = resolveActiveGateway(merchantId);
        if (!isPayPal(gateway)) {
            throw new GatewayException(
                'This checkout is not connected to PayPal. This merchant is on ' + gateway.Gateway_Name__c + '.'
            );
        }
        return PayForcePayPalAdapter.captureOrder(gateway, payPalOrderId.trim());
    }

    // ------------------------------------------------------------------ refund

    /**
     * Returns money for a captured transaction.
     *
     * Stripe and PayPal are wired for this. The generic dialect has no agreed refund contract, so
     * rather than invent one and have it silently do nothing, an unsupported gateway says so plainly.
     */
    public static AuthResult refund(Id merchantId, String transactionToken, Decimal amount, String currencyCode) {
        return refund(merchantId, transactionToken, amount, currencyCode, null);
    }

    /**
     * As above, told what had already been refunded on this payment. Stripe and PayPal both treat a repeated
     * request key as the same request, so that figure goes into the key: a second refund of the same amount
     * is then a new request, while a double click or a retry of one refund still replays. Braintree takes
     * no request key and ignores it.
     */
    public static AuthResult refund(
        Id merchantId, String transactionToken, Decimal amount, String currencyCode, String refundScope
    ) {
        return refund(merchantId, null, transactionToken, amount, currencyCode, refundScope);
    }

    /**
     * As above, sent to the gateway that TOOK the payment.
     *
     * The merchant's active gateway is whichever is switched on today, which stops being the one that took
     * an older payment the moment the merchant changes gateway. Refunding by the active one sent an Authorize.Net
     * or Braintree transaction id to PayPal (or refused it outright), so every payment from before a switch
     * could no longer be refunded. The payment's own connection decides now; the active one is only the
     * fallback for a payment with no connection recorded, or one whose connection has since been removed.
     *
     * @param gatewayConnectionId Payment__c.Gateway_Connection__c, or null to use the active gateway
     */
    public static AuthResult refund(
        Id merchantId, Id gatewayConnectionId, String transactionToken, Decimal amount, String currencyCode,
        String refundScope
    ) {
        requirePositiveAmount(amount);
        if (String.isBlank(transactionToken)) {
            throw new GatewayException(TRANSACTION_TOKEN_REQUIRED_MESSAGE);
        }

        Gateway_Connection__c gateway = resolveGatewayFor(merchantId, gatewayConnectionId);
        String namedCredential = namedCredentialFor(gateway);

        if (isAuthorizeNet(gateway)) {
            return refundAuthorizeNet(gateway, transactionToken.trim(), normaliseAmount(amount));
        }
        if (isPayPal(gateway)) {
            return PayForcePayPalAdapter.refundCapture(
                gateway, transactionToken.trim(), normaliseAmount(amount), normaliseCurrencyCode(currencyCode), refundScope
            );
        }
        if (isBraintree(gateway)) {
            return PayForceBraintreeAdapter.refund(gateway, transactionToken.trim(), normaliseAmount(amount));
        }
        if (isRazorpay(gateway)) {
            return PayForceRazorpayAdapter.refund(
                gateway, transactionToken.trim(), normaliseAmount(amount), normaliseCurrencyCode(currencyCode)
            );
        }
        if (!isStripe(gateway)) {
            throw new GatewayException(
                'Refunds through GatewayForce are only wired for Stripe, PayPal, Braintree, Authorize.Net and Razorpay. This merchant is on ' +
                gateway.Gateway_Name__c + '.'
            );
        }
        return PayForceStripeAdapter.refund(
            namedCredential, transactionToken.trim(), normaliseAmount(amount), normaliseCurrencyCode(currencyCode), refundScope
        );
    }

    /**
     * The connection a refund goes to: the payment's own when it names one that still belongs to this
     * merchant, otherwise the merchant's active connection. Selects the same columns as
     * resolveActiveGateway so every adapter finds the credentials it reads - keep the two in step.
     */
    private static Gateway_Connection__c resolveGatewayFor(Id merchantId, Id gatewayConnectionId) {
        if (gatewayConnectionId != null && merchantId != null) {
            List<Gateway_Connection__c> own = [
                SELECT Id, Name, Merchant__c, Gateway_Name__c, Environment__c, Named_Credential_API_Name__c,
                       Publishable_Key__c, Connection_Status__c, Is_Active__c, Is_Default__c, Routing_Priority__c,
                       Authorize_Net_Api_Login_Id__c, Authorize_Net_Transaction_Key__c,
                       PayPal_Client_Id__c, PayPal_Client_Secret__c, Braintree_Private_Key__c,
                       Razorpay_Key_Secret__c
                FROM Gateway_Connection__c
                WHERE Id = :gatewayConnectionId AND Merchant__c = :merchantId
                LIMIT 1
            ];
            if (!own.isEmpty()) {
                return own[0];
            }
        }
        return resolveActiveGateway(merchantId);
    }

    // ------------------------------------------------------------------ Authorize.Net refund and void

    /** Authorize.Net's own name for a payment that has been paid out to the merchant: only these can be refunded. */
    private static final Set<String> AUTHORIZE_NET_SETTLED = new Set<String>{ 'settledSuccessfully' };
    /** Taken or held but not yet settled: these cannot be refunded, only cancelled whole by a void. */
    private static final Set<String> AUTHORIZE_NET_UNSETTLED = new Set<String>{
        'capturedPendingSettlement', 'authorizedPendingCapture'
    };
    private static final String AUTHORIZE_NET_REFUND = 'refundTransaction';
    private static final String AUTHORIZE_NET_VOID = 'voidTransaction';

    @TestVisible
    private static final String AUTHORIZE_NET_NOT_SETTLED_PARTIAL_MESSAGE =
        'Authorize.Net can only refund part of a payment once it has settled, usually the next business day. ' +
        'Until then you can refund the full amount, which cancels the payment, or try again after it settles.';

    /** What Authorize.Net says about one transaction - only the parts a refund decision needs. */
    private class AuthorizeNetTransaction {
        String status;
        Decimal amount;
        String cardLast4;
        Boolean isBankAccount = false;
    }

    /**
     * Returns money for an Authorize.Net payment, or cancels it.
     *
     * Authorize.Net refunds only a payment that has SETTLED, which happens in a nightly batch. Until then the
     * payment can only be voided, and a void cancels the whole of it. So the transaction is looked up first
     * and the call follows what it is: settled becomes a refundTransaction (any amount up to what is left);
     * unsettled becomes a voidTransaction only when the amount asked for is the whole payment. A part of an
     * unsettled payment is refused with the reason, never quietly turned into a full cancellation.
     *
     * A refundTransaction on a card needs the card's last four digits, which Authorize.Net returns with the
     * transaction details, so nothing about the card is stored here. A settled bank (ACH) payment would need
     * the bank account details and is not supported; an unsettled one can still be voided.
     */
    private static AuthResult refundAuthorizeNet(Gateway_Connection__c gateway, String transId, Decimal amount) {
        AuthorizeNetTransaction found = authorizeNetDetails(gateway, transId);

        if (AUTHORIZE_NET_UNSETTLED.contains(found.status)) {
            if (found.amount != null && amount.setScale(2) != found.amount.setScale(2)) {
                return failedResult('REQUEST_REJECTED', AUTHORIZE_NET_NOT_SETTLED_PARTIAL_MESSAGE);
            }
            return authorizeNetCancelOrReturn(gateway, AUTHORIZE_NET_VOID, null, null, transId);
        }
        if (AUTHORIZE_NET_SETTLED.contains(found.status)) {
            if (found.isBankAccount) {
                return failedResult(
                    'REQUEST_REJECTED',
                    'Refunds of settled bank (ACH) payments are not supported yet. Refund it from the Authorize.Net dashboard.'
                );
            }
            if (String.isBlank(found.cardLast4)) {
                return failedResult('REQUEST_REJECTED', 'Authorize.Net did not return the card details this refund needs.');
            }
            return authorizeNetCancelOrReturn(gateway, AUTHORIZE_NET_REFUND, amount, found.cardLast4, transId);
        }
        return failedResult(
            'REQUEST_REJECTED',
            'Authorize.Net reports this transaction as "' + found.status + '", so it cannot be refunded.'
        );
    }

    private static AuthResult failedResult(String code, String message) {
        AuthResult result = new AuthResult();
        result.success = false;
        result.responseCode = code;
        result.errorMessage = truncate(message, ERROR_MESSAGE_MAX_LENGTH);
        return result;
    }

    /** getTransactionDetailsRequest: whether the payment has settled, how much it was, and the card's last four. */
    private static AuthorizeNetTransaction authorizeNetDetails(Gateway_Connection__c gateway, String transId) {
        if (String.isBlank(gateway.Authorize_Net_Api_Login_Id__c) || String.isBlank(gateway.Authorize_Net_Transaction_Key__c)) {
            throw new GatewayException(CREDENTIALS_MISSING_MESSAGE);
        }
        JSONGenerator payload = JSON.createGenerator(false);
        payload.writeStartObject();
        payload.writeFieldName('getTransactionDetailsRequest');
        payload.writeStartObject();
        payload.writeFieldName('merchantAuthentication');
        payload.writeStartObject();
        payload.writeStringField('name', gateway.Authorize_Net_Api_Login_Id__c);
        payload.writeStringField('transactionKey', gateway.Authorize_Net_Transaction_Key__c);
        payload.writeEndObject();
        payload.writeStringField('transId', transId);
        payload.writeEndObject();
        payload.writeEndObject();

        HttpRequest request = new HttpRequest();
        request.setEndpoint(CALLOUT_PREFIX + namedCredentialFor(gateway) + AUTHORIZE_NET_PATH);
        request.setMethod(HTTP_POST);
        request.setHeader('Content-Type', 'application/json');
        request.setTimeout(CALLOUT_TIMEOUT_MS);
        request.setBody(payload.getAsString());

        HttpResponse response;
        try {
            response = new Http().send(request);
        } catch (System.CalloutException e) {
            throw new GatewayException(truncate(redactPanShapedRuns(e.getMessage()), ERROR_MESSAGE_MAX_LENGTH));
        }
        Map<String, Object> body = parseAuthorizeNetBody(response.getBody());
        Object messages = (body == null) ? null : body.get('messages');
        Boolean ok = messages instanceof Map<String, Object>
            && 'Ok'.equalsIgnoreCase(str(((Map<String, Object>) messages).get('resultCode')));
        Object transactionValue = (body == null) ? null : body.get('transaction');
        if (!ok || !(transactionValue instanceof Map<String, Object>)) {
            throw new GatewayException(
                truncate(redactPanShapedRuns(body == null ? 'Authorize.Net returned no readable answer.' : authorizeNetTopLevelMessage(body)), ERROR_MESSAGE_MAX_LENGTH)
            );
        }

        Map<String, Object> details = (Map<String, Object>) transactionValue;
        AuthorizeNetTransaction found = new AuthorizeNetTransaction();
        found.status = str(details.get('transactionStatus'));
        String amountText = str(details.get('authAmount'));
        found.amount = String.isBlank(amountText) ? null : Decimal.valueOf(amountText);
        Object paymentValue = details.get('payment');
        if (paymentValue instanceof Map<String, Object>) {
            Map<String, Object> payment = (Map<String, Object>) paymentValue;
            Object card = payment.get('creditCard');
            if (card instanceof Map<String, Object>) {
                String masked = str(((Map<String, Object>) card).get('cardNumber'));
                found.cardLast4 = (masked != null && masked.length() >= 4) ? masked.right(4) : null;
            }
            found.isBankAccount = payment.get('bankAccount') instanceof Map<String, Object>;
        }
        return found;
    }

    /**
     * One createTransactionRequest that either returns money (refundTransaction: amount, the card's last four
     * and an expiry of XXXX, which Authorize.Net accepts for a refund) or cancels the payment whole
     * (voidTransaction: just the reference). Field order is Authorize.Net's own and must not change.
     */
    private static AuthResult authorizeNetCancelOrReturn(
        Gateway_Connection__c gateway, String transactionType, Decimal amount, String cardLast4, String refTransId
    ) {
        JSONGenerator payload = JSON.createGenerator(false);
        payload.writeStartObject();
        payload.writeFieldName('createTransactionRequest');
        payload.writeStartObject();
        payload.writeFieldName('merchantAuthentication');
        payload.writeStartObject();
        payload.writeStringField('name', gateway.Authorize_Net_Api_Login_Id__c);
        payload.writeStringField('transactionKey', gateway.Authorize_Net_Transaction_Key__c);
        payload.writeEndObject();
        payload.writeFieldName('transactionRequest');
        payload.writeStartObject();
        payload.writeStringField('transactionType', transactionType);
        if (amount != null) {
            payload.writeStringField('amount', String.valueOf(amount));
        }
        if (String.isNotBlank(cardLast4)) {
            payload.writeFieldName('payment');
            payload.writeStartObject();
            payload.writeFieldName('creditCard');
            payload.writeStartObject();
            payload.writeStringField('cardNumber', cardLast4);
            payload.writeStringField('expirationDate', 'XXXX');
            payload.writeEndObject();
            payload.writeEndObject();
        }
        payload.writeStringField('refTransId', refTransId);
        payload.writeEndObject();
        payload.writeEndObject();
        payload.writeEndObject();

        HttpRequest request = new HttpRequest();
        request.setEndpoint(CALLOUT_PREFIX + namedCredentialFor(gateway) + AUTHORIZE_NET_PATH);
        request.setMethod(HTTP_POST);
        request.setHeader('Content-Type', 'application/json');
        request.setTimeout(CALLOUT_TIMEOUT_MS);
        request.setBody(payload.getAsString());

        try {
            return interpretAuthorizeNet(new Http().send(request));
        } catch (System.CalloutException e) {
            return failedResult(CALLOUT_ERROR_CODE, redactPanShapedRuns(e.getMessage()));
        }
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
        if (isPayPal(gateway)) {
            return PayForcePayPalAdapter.ping(gateway);
        }
        if (isAuthorizeNet(gateway)) {
            return pingAuthorizeNet(gateway);
        }
        if (isBraintree(gateway)) {
            return pingBraintree(gateway);
        }
        if (isRazorpay(gateway)) {
            return pingRazorpay(gateway);
        }
        if (!isStripe(gateway)) {
            AuthResult unsupported = new AuthResult();
            unsupported.success = false;
            unsupported.responseCode = 'UNSUPPORTED';
            unsupported.errorMessage =
                'A live connection test is only wired for Stripe, PayPal, Authorize.Net, Braintree and Razorpay. ' + gateway.Gateway_Name__c +
                ' is saved but cannot be verified from here yet.';
            return unsupported;
        }
        return PayForceStripeAdapter.ping(namedCredential);
    }

    /**
     * Authorize.Net's own authenticateTestRequest: it needs a valid API Login ID and Transaction Key
     * and nothing else, and moves no money. A bare GET on the API host cannot stand in for it - the
     * host answers 401/403 whatever credentials are held, so it can only ever report "rejected".
     *
     * The verdict is in the body, not the HTTP status (Authorize.Net answers 200 for a bad login
     * too): messages.resultCode is Ok or Error, with the reason in messages.message[0].text.
     */
    private static AuthResult pingAuthorizeNet(Gateway_Connection__c gateway) {
        AuthResult result = new AuthResult();
        result.success = false;

        Gateway_Connection__c stored = [
            SELECT Id, Gateway_Name__c, Named_Credential_API_Name__c,
                   Authorize_Net_Api_Login_Id__c, Authorize_Net_Transaction_Key__c
            FROM Gateway_Connection__c
            WHERE Id = :gateway.Id
            LIMIT 1
        ];
        if (String.isBlank(stored.Authorize_Net_Api_Login_Id__c) || String.isBlank(stored.Authorize_Net_Transaction_Key__c)) {
            result.responseCode = 'CREDENTIALS_MISSING';
            result.errorMessage = 'Enter and save the API Login ID and Transaction Key for this connection first.';
            return result;
        }

        JSONGenerator payload = JSON.createGenerator(false);
        payload.writeStartObject();
        payload.writeFieldName('authenticateTestRequest');
        payload.writeStartObject();
        payload.writeFieldName('merchantAuthentication');
        payload.writeStartObject();
        payload.writeStringField('name', stored.Authorize_Net_Api_Login_Id__c);
        payload.writeStringField('transactionKey', stored.Authorize_Net_Transaction_Key__c);
        payload.writeEndObject();
        payload.writeEndObject();
        payload.writeEndObject();

        HttpRequest request = new HttpRequest();
        request.setEndpoint(CALLOUT_PREFIX + namedCredentialFor(stored) + AUTHORIZE_NET_PATH);
        request.setMethod(HTTP_POST);
        request.setHeader('Content-Type', 'application/json');
        request.setTimeout(CALLOUT_TIMEOUT_MS);
        request.setBody(payload.getAsString());

        try {
            HttpResponse response = new Http().send(request);
            result.responseCode = truncate(String.valueOf(response.getStatusCode()), RESPONSE_CODE_MAX_LENGTH);
            Map<String, Object> body = parseAuthorizeNetBody(response.getBody());
            Object messages = body == null ? null : body.get('messages');
            if (messages instanceof Map<String, Object>
                && 'Ok'.equalsIgnoreCase(str(((Map<String, Object>) messages).get('resultCode')))) {
                result.success = true;
                return result;
            }
            result.errorMessage = body == null
                ? 'Authorize.Net returned an unreadable response (HTTP ' + response.getStatusCode() + ').'
                : truncate(authorizeNetTopLevelMessage(body), ERROR_MESSAGE_MAX_LENGTH);
        } catch (System.CalloutException e) {
            result.responseCode = CALLOUT_ERROR_CODE;
            result.errorMessage = truncate(redactPanShapedRuns(e.getMessage()), ERROR_MESSAGE_MAX_LENGTH);
        }
        return result;
    }

    /**
     * Settles everything an authOnlyTransaction is holding, without being told how much that is -
     * Authorize.Net's own priorAuthCaptureTransaction takes the original authorised amount when
     * none is given, the same contract PayForceStripeAdapter.captureHeld relies on for Stripe. For
     * the automatic capture that follows a checkout: the amount that must be taken is whatever the
     * payer actually authorised, not a figure recomputed here.
     */
    public static AuthResult captureAuthorizeNetHeld(Gateway_Connection__c gateway, String transactionToken) {
        return authorizeNetTransaction(gateway, AUTHORIZE_NET_PRIOR_AUTH_CAPTURE, null, null, null, transactionToken);
    }

    private static Boolean isStripe(Gateway_Connection__c gateway) {
        return gateway != null && PayForceStripeAdapter.GATEWAY_NAME.equalsIgnoreCase(gateway.Gateway_Name__c);
    }

    private static Boolean isAuthorizeNet(Gateway_Connection__c gateway) {
        return gateway != null && AUTHORIZE_NET_GATEWAY_NAME.equalsIgnoreCase(gateway.Gateway_Name__c);
    }

    private static Boolean isPayPal(Gateway_Connection__c gateway) {
        return gateway != null && PAYPAL_GATEWAY_NAME.equalsIgnoreCase(gateway.Gateway_Name__c);
    }

    private static Boolean isBraintree(Gateway_Connection__c gateway) {
        return gateway != null && PayForceBraintreeAdapter.GATEWAY_NAME.equalsIgnoreCase(gateway.Gateway_Name__c);
    }

    private static Boolean isRazorpay(Gateway_Connection__c gateway) {
        return gateway != null && PayForceRazorpayAdapter.GATEWAY_NAME.equalsIgnoreCase(gateway.Gateway_Name__c);
    }

    /** Razorpay's connection test. Re-reads the keys for the same reason pingBraintree does. */
    private static AuthResult pingRazorpay(Gateway_Connection__c gateway) {
        Gateway_Connection__c stored = [
            SELECT Id, Gateway_Name__c, Named_Credential_API_Name__c, Publishable_Key__c, Razorpay_Key_Secret__c
            FROM Gateway_Connection__c
            WHERE Id = :gateway.Id
            LIMIT 1
        ];
        return PayForceRazorpayAdapter.ping(stored);
    }

    // ------------------------------------------------------------------ Razorpay

    /**
     * Opens a Razorpay Order for a link - the step that takes the place of a payment method token, since
     * Razorpay's payer pays in Razorpay's own window and nothing is typed into our page. The amount is the
     * link's, passed in by the checkout controller after it has validated the link; it never comes from the browser.
     *
     * @param receipt the link's own name, kept on the order so confirmRazorpayPayment can prove a payment
     *                belongs to this link.
     */
    public static PayForceRazorpayAdapter.OrderResult createRazorpayOrder(
        Id merchantId, Decimal amount, String currencyCode, String receipt
    ) {
        requirePositiveAmount(amount);
        Gateway_Connection__c gateway = resolveActiveGateway(merchantId);
        if (!isRazorpay(gateway)) {
            throw new GatewayException(
                'This checkout is not connected to Razorpay. This merchant is on ' + gateway.Gateway_Name__c + '.'
            );
        }
        namedCredentialFor(gateway);
        return PayForceRazorpayAdapter.createOrder(
            gateway, normaliseAmount(amount), normaliseCurrencyCode(currencyCode), receipt
        );
    }

    /**
     * Verifies and takes a payment the payer has just made in Razorpay's window. The signature and the
     * order/payment lookups are PayForceRazorpayAdapter.confirm's; this resolves the gateway the same way
     * every other entry point here does.
     */
    public static AuthResult confirmRazorpayPayment(
        Id merchantId, String orderId, String paymentId, String signature,
        Decimal expectedAmount, String currencyCode, String receipt
    ) {
        requirePositiveAmount(expectedAmount);
        Gateway_Connection__c gateway = resolveActiveGateway(merchantId);
        if (!isRazorpay(gateway)) {
            throw new GatewayException(
                'This checkout is not connected to Razorpay. This merchant is on ' + gateway.Gateway_Name__c + '.'
            );
        }
        namedCredentialFor(gateway);
        return PayForceRazorpayAdapter.confirm(
            gateway, orderId, paymentId, signature, normaliseAmount(expectedAmount),
            normaliseCurrencyCode(currencyCode), receipt
        );
    }

    /**
     * Braintree's own `ping` query. The caller may hand over a connection read with only a few columns
     * (the Config Hub test does), so the credentials are re-read here, the way pingAuthorizeNet does.
     */
    private static AuthResult pingBraintree(Gateway_Connection__c gateway) {
        Gateway_Connection__c stored = [
            SELECT Id, Gateway_Name__c, Named_Credential_API_Name__c, Publishable_Key__c, Braintree_Private_Key__c
            FROM Gateway_Connection__c
            WHERE Id = :gateway.Id
            LIMIT 1
        ];
        return PayForceBraintreeAdapter.ping(stored);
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

    // ------------------------------------------------------------------ Authorize.Net transport

    /**
     * Sends one createTransactionRequest to Authorize.Net and interprets its answer.
     *
     * transactionType picks the operation - AUTHORIZE_NET_AUTH_ONLY holds funds without taking
     * them, matching every other gateway's capture_method=manual posture; AUTHORIZE_NET_PRIOR_AUTH_CAPTURE
     * settles a hold authOnlyTransaction already placed, addressed by the transId that call
     * returned as transactionToken. Both go to the same endpoint; only opaqueValue vs. refTransId
     * differs between the two calls.
     *
     * merchantAuthentication travels in the body because Authorize.Net's API has no other place
     * for it - see Authorize_Net_Api_Login_Id__c's field description for why that means this
     * method, alone in the class, reads a gateway secret directly rather than through the Named
     * Credential the endpoint itself still comes from.
     */
    private static AuthResult authorizeNetTransaction(
        Gateway_Connection__c gateway, String transactionType, Decimal amount, String currencyCode,
        String opaqueValue, String refTransId
    ) {
        // Every card call, unchanged: no order description.
        return authorizeNetTransaction(
            gateway, transactionType, amount, currencyCode, opaqueValue, refTransId, null
        );
    }

    /** As above, with an order description - only the bank debit sends one. */
    private static AuthResult authorizeNetTransaction(
        Gateway_Connection__c gateway, String transactionType, Decimal amount, String currencyCode,
        String opaqueValue, String refTransId, String orderDescription
    ) {
        String loginId = gateway.Authorize_Net_Api_Login_Id__c;
        String transactionKey = gateway.Authorize_Net_Transaction_Key__c;
        if (String.isBlank(loginId) || String.isBlank(transactionKey)) {
            throw new GatewayException(CREDENTIALS_MISSING_MESSAGE);
        }

        JSONGenerator payload = JSON.createGenerator(false);
        payload.writeStartObject();
        payload.writeFieldName('createTransactionRequest');
        payload.writeStartObject();

        payload.writeFieldName('merchantAuthentication');
        payload.writeStartObject();
        payload.writeStringField('name', loginId);
        payload.writeStringField('transactionKey', transactionKey);
        payload.writeEndObject();

        payload.writeFieldName('transactionRequest');
        payload.writeStartObject();
        payload.writeStringField('transactionType', transactionType);
        /*
         * Omitted rather than written as the literal string "null": captureAuthorizeNetHeld calls
         * this with no amount at all, on purpose - see that method's own header on why Authorize.Net
         * capturing the original authorised amount by itself is exactly what an automatic capture
         * needs, the same contract PayForceStripeAdapter.captureHeld relies on for Stripe.
         */
        if (amount != null) {
            payload.writeStringField('amount', String.valueOf(amount));
        }
        if (String.isNotBlank(currencyCode)) {
            payload.writeStringField('currencyCode', currencyCode);
        }
        if (String.isNotBlank(opaqueValue)) {
            payload.writeFieldName('payment');
            payload.writeStartObject();
            payload.writeFieldName('opaqueData');
            payload.writeStartObject();
            payload.writeStringField('dataDescriptor', AUTHORIZE_NET_OPAQUE_DESCRIPTOR);
            payload.writeStringField('dataValue', opaqueValue);
            payload.writeEndObject();
            payload.writeEndObject();
        }
        if (String.isNotBlank(refTransId)) {
            payload.writeStringField('refTransId', refTransId);
        }
        if (String.isNotBlank(orderDescription)) {
            payload.writeFieldName('order');
            payload.writeStartObject();
            payload.writeStringField('description', orderDescription);
            payload.writeEndObject();
        }
        payload.writeEndObject(); // transactionRequest

        payload.writeEndObject(); // createTransactionRequest
        payload.writeEndObject();

        HttpRequest request = new HttpRequest();
        request.setEndpoint(CALLOUT_PREFIX + namedCredentialFor(gateway) + AUTHORIZE_NET_PATH);
        request.setMethod(HTTP_POST);
        request.setHeader('Content-Type', 'application/json');
        request.setTimeout(CALLOUT_TIMEOUT_MS);
        request.setBody(payload.getAsString());

        try {
            return interpretAuthorizeNet(new Http().send(request));
        } catch (System.CalloutException e) {
            AuthResult result = new AuthResult();
            result.success = false;
            result.responseCode = CALLOUT_ERROR_CODE;
            result.errorMessage = truncate(redactPanShapedRuns(e.getMessage()), ERROR_MESSAGE_MAX_LENGTH);
            return result;
        }
    }

    /**
     * Turns an Authorize.Net response into an AuthResult.
     *
     * Authorize.Net answers HTTP 200 for almost everything - a decline, a bad merchantAuthentication,
     * a validation error - so the real verdict lives in the body: transactionResponse.responseCode
     * when a transaction was actually attempted, top-level messages.resultCode when it was not (an
     * authentication failure never gets that far).
     */
    private static AuthResult interpretAuthorizeNet(HttpResponse response) {
        AuthResult result = new AuthResult();
        result.success = false;
        result.responseCode = truncate(String.valueOf(response.getStatusCode()), RESPONSE_CODE_MAX_LENGTH);

        String body = response.getBody();
        if (response.getStatusCode() < 200 || response.getStatusCode() >= 300) {
            result.errorMessage = String.isBlank(body)
                ? 'Authorize.Net returned HTTP ' + response.getStatusCode() + ' with no response body.'
                : truncate(redactPanShapedRuns(body), ERROR_MESSAGE_MAX_LENGTH);
            return result;
        }

        Map<String, Object> payload = parseAuthorizeNetBody(body);
        if (payload == null) {
            result.errorMessage = truncate(redactPanShapedRuns(body), ERROR_MESSAGE_MAX_LENGTH);
            return result;
        }

        Object transactionResponseValue = payload.get('transactionResponse');
        Map<String, Object> transactionResponse = (transactionResponseValue instanceof Map<String, Object>)
            ? (Map<String, Object>) transactionResponseValue
            : null;
        String code = (transactionResponse == null) ? null : str(transactionResponse.get('responseCode'));

        /*
         * A blank code covers two shapes Authorize.Net actually sends, not one: no
         * transactionResponse object at all, and - confirmed against the real sandbox, both ways -
         * an empty transactionResponse shell (no responseCode, no transId) alongside a top-level
         * messages.resultCode of Error. A bad merchantAuthentication (E00007) answers this second
         * way, and so does a structurally invalid payment - a malformed or already-consumed opaque
         * token (E00117) - which is why this is labelled by what is true (no transaction was ever
         * attempted) rather than guessing which of those it was from the shape alone.
         */
        if (String.isBlank(code)) {
            result.responseCode = 'REQUEST_REJECTED';
            result.errorMessage = truncate(redactPanShapedRuns(authorizeNetTopLevelMessage(payload)), ERROR_MESSAGE_MAX_LENGTH);
            return result;
        }

        result.responseCode = truncate(code, RESPONSE_CODE_MAX_LENGTH);
        result.transactionToken = truncate(str(transactionResponse.get('transId')), TRANSACTION_TOKEN_MAX_LENGTH);
        result.success = AUTHORIZE_NET_APPROVED.equals(code);

        if (!result.success) {
            result.errorMessage = truncate(
                redactPanShapedRuns(authorizeNetTransactionErrorMessage(transactionResponse)), ERROR_MESSAGE_MAX_LENGTH
            );
        }
        return result;
    }

    /** Authorize.Net prefixes every response with a UTF-8 byte order mark; deserializeUntyped rejects it outright. */
    private static Map<String, Object> parseAuthorizeNetBody(String body) {
        if (String.isBlank(body)) {
            return null;
        }
        String cleaned = body.startsWith('ï»¿') ? body.substring(1) : body;
        try {
            Object parsed = JSON.deserializeUntyped(cleaned);
            return (parsed instanceof Map<String, Object>) ? (Map<String, Object>) parsed : null;
        } catch (Exception e) {
            return null;
        }
    }

    private static String authorizeNetTopLevelMessage(Map<String, Object> payload) {
        Object messagesValue = payload.get('messages');
        String text = (messagesValue instanceof Map<String, Object>)
            ? authorizeNetFirstMessageText((Map<String, Object>) messagesValue, 'text')
            : null;
        return String.isBlank(text) ? 'Authorize.Net refused the request.' : text;
    }

    private static String authorizeNetTransactionErrorMessage(Map<String, Object> transactionResponse) {
        String errorText = authorizeNetFirstErrorText(transactionResponse.get('errors'));
        if (String.isNotBlank(errorText)) {
            return errorText;
        }
        Object messagesValue = transactionResponse.get('messages');
        String messageText = (messagesValue instanceof Map<String, Object>)
            ? authorizeNetFirstMessageText((Map<String, Object>) messagesValue, 'description')
            : null;
        return String.isBlank(messageText) ? 'Authorize.Net did not approve this transaction.' : messageText;
    }

    /** container.message[0][textKey] - the shape both top-level `messages` and a transactionResponse's own `messages` share. */
    private static String authorizeNetFirstMessageText(Map<String, Object> messagesContainer, String textKey) {
        Object messageList = messagesContainer.get('message');
        if (!(messageList instanceof List<Object>) || ((List<Object>) messageList).isEmpty()) {
            return null;
        }
        Object first = ((List<Object>) messageList)[0];
        return (first instanceof Map<String, Object>) ? str(((Map<String, Object>) first).get(textKey)) : null;
    }

    /** A bare list of {errorCode, errorText} - transactionResponse.errors' own shape, one level shallower than messages. */
    private static String authorizeNetFirstErrorText(Object errorsList) {
        if (!(errorsList instanceof List<Object>) || ((List<Object>) errorsList).isEmpty()) {
            return null;
        }
        Object first = ((List<Object>) errorsList)[0];
        return (first instanceof Map<String, Object>) ? str(((Map<String, Object>) first).get('errorText')) : null;
    }

    private static String str(Object value) {
        return (value == null) ? null : String.valueOf(value);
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