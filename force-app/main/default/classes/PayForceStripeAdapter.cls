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
    private static final String PATH_CUSTOMERS = '/v1/customers';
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

    // ------------------------------------------------------------------ on-page payment intent

    /** What the browser needs to mount Stripe Elements and confirm a payment on our own page. */
    public class IntentResult {
        @AuraEnabled public Boolean success = false;
        /** pi_... - the intent the page is about to confirm, and what we reconcile against after. */
        @AuraEnabled public String intentId;
        /**
         * The one value that makes on-page confirmation possible, and the reason this method exists.
         *
         * A client secret authorises exactly one thing: confirming THIS intent, for THIS amount. It
         * is not an API key, it cannot list or create anything, and Stripe designed it to be handed
         * to a browser. It still names a specific payment, so it is minted per page load against a
         * live link and never stored on a record.
         */
        @AuraEnabled public String clientSecret;
        @AuraEnabled public String publishableKey;
        /**
         * The link token this intent was created for, read back out of Stripe's own metadata.
         *
         * The equivalent of SessionResult.clientReference for the hosted-checkout flow: it is what
         * lets the caller refuse an intent that belongs to somebody else's payment.
         */
        @AuraEnabled public String linkReference;
        @AuraEnabled public String status;
        @AuraEnabled public Decimal amount;
        @AuraEnabled public String currencyCode;
        @AuraEnabled public String errorMessage;
        /**
         * Set only when the intent was created for Auto Pay EMI (createPaymentIntent's
         * saveForFutureUse overload) or read back by retrievePaymentIntent for one that was. The
         * Stripe Customer the saved card is attached to - see PayForceEmiAutoChargeBatch.
         */
        @AuraEnabled public String customerId;
        /**
         * The PaymentMethod Stripe attached the card to on confirmation (pm_...), read back by
         * retrievePaymentIntent. Null until the payer has actually confirmed a card - there is
         * nothing to save before that.
         */
        @AuraEnabled public String paymentMethodId;
        /**
         * What Stripe needs the payer to do before this intent can settle, read back by
         * retrievePaymentIntent when status is requires_action. verify_with_microdeposits is the
         * only value this app currently acts on - see createBankPaymentIntent's header on why ACH
         * always lands here rather than at requires_capture the way a card does.
         */
        @AuraEnabled public String nextActionType;
        /**
         * Where the payer finishes that action, when nextActionType is verify_with_microdeposits -
         * Stripe's own hosted page for confirming the descriptor code or deposit amounts. Null for
         * every other nextActionType, and for every intent that never needed one at all.
         */
        @AuraEnabled public String hostedVerificationUrl;
    }

    /**
     * Creates a PaymentIntent the PAYER'S BROWSER will confirm, rather than one this class confirms.
     *
     * The difference from authorize() above is where the card is. authorize() is handed a payment
     * method that already exists and settles it server-side; this one is created empty, and Stripe
     * Elements - mounted in our own checkout page - attaches the card and confirms it directly with
     * Stripe. The card number goes from the payer's browser to Stripe and touches nothing of ours on
     * the way, which is what keeps a checkout that LOOKS like ours out of PCI scope.
     *
     * capture_method=manual, exactly as everywhere else in GatewayForce: the money is held, and
     * PayForceAutoCapture settles it the moment the checkout confirms - or an operator does later.
     *
     * automatic_payment_methods lets Stripe decide which methods to offer from what the merchant has
     * enabled in their Stripe dashboard, which is what fills the Payment Element's own tabs. Unlike
     * authorize() redirects are allowed here: there IS a browser to send somewhere, and a method
     * like UPI or a 3DS step needs one.
     *
     * @param idempotencyScope something unique to this payment - the link token - so two payers
     *        paying the same amount do not collide onto one intent. See authorize() on why.
     */
    public static IntentResult createPaymentIntent(
        String namedCredential, Decimal amount, String currencyCode, String description,
        String clientReference, String publishableKey, String idempotencyScope
    ) {
        // Unchanged from before Auto Pay EMI existed: no customer, no saved card.
        return createPaymentIntent(
            namedCredential, amount, currencyCode, description, clientReference, publishableKey,
            idempotencyScope, false, null, null
        );
    }

    /**
     * As createPaymentIntent above, and able to leave the card attached to a Stripe Customer for
     * PayForceEmiAutoChargeBatch to charge again without the payer present.
     *
     * @param saveForFutureUse true to ask Stripe for setup_future_usage=off_session - the flag that
     *        tells Stripe this card may be charged again later with nobody at the browser, which is
     *        also what makes Stripe hold it to a stricter authentication bar now, in exchange.
     * @param existingCustomerId the plan's Stripe Customer from an earlier instalment, or blank to
     *        mint one now. Never set when saveForFutureUse is false - there would be nothing to
     *        attach a card to no one asked to save.
     * @param payerEmail only used to label a newly created customer; Stripe does not require it.
     *
     * If creating the customer fails, the intent is still created as a normal one-time payment
     * rather than failing the checkout over an opt-in enhancement - see the WHY below.
     */
    public static IntentResult createPaymentIntent(
        String namedCredential, Decimal amount, String currencyCode, String description,
        String clientReference, String publishableKey, String idempotencyScope,
        Boolean saveForFutureUse, String existingCustomerId, String payerEmail
    ) {
        Map<String, String> form = new Map<String, String>{
            'amount' => String.valueOf(minorUnits(amount, currencyCode)),
            'currency' => currencyCode.toLowerCase(),
            'capture_method' => 'manual',
            'automatic_payment_methods[enabled]' => 'true',
            'description' => String.isBlank(description) ? 'Payment' : description
        };
        if (String.isNotBlank(clientReference)) {
            // Echoed back when we reconcile, so a confirmed intent can be tied to its own link.
            form.put('metadata[link_token]', clientReference);
        }
        /*
         * WHY A FAILED CUSTOMER CREATE DOES NOT FAIL THE PAYMENT
         *
         * Auto Pay EMI is an opt-in convenience on top of a payment the payer is already making.
         * If Stripe cannot mint a customer right now, the instalment they are actually paying must
         * still go through as an ordinary one-time charge - refusing it over an enhancement nobody
         * would notice failed silently would be a worse outcome than just not offering auto-pay
         * this time. The checkbox simply has no effect; nothing above this method is told why.
         */
        String customerId = null;
        if (saveForFutureUse == true) {
            customerId = existingCustomerId;
            if (String.isBlank(customerId)) {
                CustomerResult customer = createCustomer(namedCredential, payerEmail);
                customerId = customer.success ? customer.customerId : null;
            }
            if (String.isNotBlank(customerId)) {
                form.put('customer', customerId);
                form.put('setup_future_usage', 'off_session');
            } else {
                customerId = null;
            }
        }

        IntentResult out = sendIntentCreateRequest(
            namedCredential, form, idempotencyScope, amount, currencyCode, publishableKey
        );
        out.customerId = customerId;
        return out;
    }

    /**
     * Creates a PaymentIntent restricted to a US bank account (ACH Direct Debit), for the payer's
     * BROWSER to confirm - the bank-account sibling of createPaymentIntent above.
     *
     * payment_method_types is set explicitly to us_bank_account rather than automatic_payment_methods:
     * the two are mutually exclusive on Stripe's API, and by the time this is called the payer has
     * already picked "ACH" on the checkout page, so there is nothing left for Stripe to choose
     * between. Mounting a Payment Element against the resulting client secret then offers only that
     * one method, which is what makes it read as a single bank-account field rather than a menu of
     * everything else the merchant has enabled.
     *
     * NO capture_method IS SET, UNLIKE EVERY OTHER INTENT IN THIS CLASS
     *   Stripe rejects capture_method=manual outright for us_bank_account: "capture_method=manual is
     *   not supported by payment method type us_bank_account. Use a different capture method." - an
     *   ACH debit is captured automatically the moment it is confirmed, and there is no held,
     *   not-yet-captured state for this method the way there is for a card. Leaving the field out
     *   takes Stripe's default, capture_method=automatic. This is why PayForceAutoCapture never runs
     *   for an ACH payment - HELD only matches requires_capture/unpaid, and a confirmed bank intent
     *   goes straight to processing or succeeded, never requires_capture - and why there is no
     *   Capture button step for this method either: Stripe has already done it by the time Apex
     *   ever sees the confirmed intent.
     *
     * The idempotency scope carries its own suffix rather than reusing idempotencyScope as given: the
     * digest createPaymentIntent builds does not fold in payment_method_types, so a payer who mounted
     * the card fields and then switched to the Bank Account chip would otherwise collide on the exact
     * same key as the card intent already created for that link, and Stripe would hand back the card
     * intent instead of minting a bank-only one.
     *
     * verification_method IS PINNED TO microdeposits, NOT LEFT AT STRIPE'S OWN DEFAULT
     *   Stripe's default (automatic) leads with Financial Connections - the "log in to your bank"
     *   flow - inside the Payment Element. Its own JS registers a securitypolicyviolation listener
     *   on window to detect when its iframe gets blocked, and Salesforce's Lightning Web Security
     *   refuses that call outright ("Cannot add 'securitypolicyviolation' event listener to Window
     *   object") rather than silently ignoring it - the exception escapes Stripe's own init and the
     *   Payment Element mounts nothing at all, an empty box with no iframe inside it. microdeposits
     *   skips Financial Connections entirely: the payer types a routing and account number into
     *   Stripe's own hosted field instead (still never touching this page), and Stripe verifies the
     *   account with two small deposits over the next one to two business days rather than instantly.
     *   That is a real behaviour change worth knowing about, not a cosmetic setting - see the
     *   Stripe verification_method docs. There is currently no code path here that reacts to a payer
     *   completing that later verification; the intent sits at requires_action until they do.
     */
    public static IntentResult createBankPaymentIntent(
        String namedCredential, Decimal amount, String currencyCode, String description,
        String clientReference, String publishableKey, String idempotencyScope
    ) {
        Map<String, String> form = new Map<String, String>{
            'amount' => String.valueOf(minorUnits(amount, currencyCode)),
            'currency' => currencyCode.toLowerCase(),
            'payment_method_types[0]' => 'us_bank_account',
            'payment_method_options[us_bank_account][verification_method]' => 'microdeposits',
            'description' => String.isBlank(description) ? 'Payment' : description
        };
        if (String.isNotBlank(clientReference)) {
            form.put('metadata[link_token]', clientReference);
        }
        String bankScope = String.isBlank(idempotencyScope) ? 'ach' : (idempotencyScope + ':ach');
        return sendIntentCreateRequest(namedCredential, form, bankScope, amount, currencyCode, publishableKey);
    }

    /**
     * Creates a PaymentIntent restricted to UPI, for the payer's BROWSER to confirm - the UPI
     * sibling of createBankPaymentIntent above, same reasoning throughout.
     *
     * payment_method_types is set explicitly to upi, same reason as us_bank_account above: the payer
     * has already picked "UPI" on the checkout page by the time this is called, so Stripe is never
     * asked to choose between methods.
     *
     * NO capture_method IS SET, SAME REASON AS createBankPaymentIntent
     *   UPI is a real-time push payment the payer approves in their own UPI app - there is no
     *   held-but-not-yet-captured state for it the way there is for a card, so this follows the ACH
     *   precedent and leaves capture_method at Stripe's own default rather than asserting manual
     *   without having confirmed Stripe accepts it for this method.
     */
    public static IntentResult createUpiPaymentIntent(
        String namedCredential, Decimal amount, String currencyCode, String description,
        String clientReference, String publishableKey, String idempotencyScope
    ) {
        Map<String, String> form = new Map<String, String>{
            'amount' => String.valueOf(minorUnits(amount, currencyCode)),
            'currency' => currencyCode.toLowerCase(),
            'payment_method_types[0]' => 'upi',
            'description' => String.isBlank(description) ? 'Payment' : description
        };
        if (String.isNotBlank(clientReference)) {
            form.put('metadata[link_token]', clientReference);
        }
        String upiScope = String.isBlank(idempotencyScope) ? 'upi' : (idempotencyScope + ':upi');
        return sendIntentCreateRequest(namedCredential, form, upiScope, amount, currencyCode, publishableKey);
    }

    /** The POST-and-parse tail shared by createPaymentIntent, createBankPaymentIntent and createUpiPaymentIntent. */
    private static IntentResult sendIntentCreateRequest(
        String namedCredential, Map<String, String> form, String idempotencyScope,
        Decimal amount, String currencyCode, String publishableKey
    ) {
        IntentResult out = new IntentResult();
        out.publishableKey = publishableKey;
        out.amount = amount;
        out.currencyCode = currencyCode;

        HttpRequest request = new HttpRequest();
        request.setEndpoint(CALLOUT_PREFIX + namedCredential + PATH_INTENTS);
        request.setMethod('POST');
        request.setHeader('Accept', 'application/json');
        request.setHeader('Content-Type', FORM_CONTENT_TYPE);
        request.setHeader('Idempotency-Key', idempotencyKey(new List<String>{
            'intent', String.isBlank(idempotencyScope) ? '' : idempotencyScope,
            currencyCode, String.valueOf(amount)
        }));
        request.setTimeout(TIMEOUT_MS);
        request.setBody(encode(form));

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

        out.intentId = str(body.get('id'));
        out.clientSecret = str(body.get('client_secret'));
        out.status = str(body.get('status'));
        out.success = String.isNotBlank(out.clientSecret);
        if (!out.success) {
            out.errorMessage = 'Stripe created the payment but returned nothing for the page to confirm.';
        }
        return out;
    }

    /**
     * Reads a PaymentIntent back from Stripe after the page says it confirmed one.
     *
     * The page's word is not evidence - a payer could call the LWC's own method with any intent id -
     * so what actually happened is read from Stripe and only that is recorded. The metadata written
     * at creation time is returned too, so the caller can check the intent belongs to the link on
     * screen rather than to somebody else's payment.
     */
    public static IntentResult retrievePaymentIntent(String namedCredential, String intentId) {
        IntentResult out = new IntentResult();
        out.intentId = intentId;

        HttpRequest request = new HttpRequest();
        request.setEndpoint(
            CALLOUT_PREFIX + namedCredential + PATH_INTENTS + '/' + EncodingUtil.urlEncode(intentId, 'UTF-8')
        );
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
            out.errorMessage = 'Stripe does not recognise that payment.';
            return out;
        }
        Map<String, Object> body = parse(response.getBody());
        if (body == null) {
            out.errorMessage = 'Stripe returned something that is not a payment.';
            return out;
        }

        out.status = str(body.get('status'));
        out.amount = (body.get('amount') == null)
            ? null
            : Decimal.valueOf(String.valueOf(body.get('amount')));
        out.currencyCode = str(body.get('currency'));
        out.intentId = str(body.get('id'));
        if (body.get('metadata') instanceof Map<String, Object>) {
            Map<String, Object> meta = (Map<String, Object>) body.get('metadata');
            out.linkReference = str(meta.get('link_token'));
        }
        if (body.get('next_action') instanceof Map<String, Object>) {
            Map<String, Object> nextAction = (Map<String, Object>) body.get('next_action');
            out.nextActionType = str(nextAction.get('type'));
            if ('verify_with_microdeposits'.equals(out.nextActionType)
                    && nextAction.get('verify_with_microdeposits') instanceof Map<String, Object>) {
                Map<String, Object> verify = (Map<String, Object>) nextAction.get('verify_with_microdeposits');
                out.hostedVerificationUrl = str(verify.get('hosted_verification_url'));
            }
        }
        /*
         * payment_method comes back as a bare id (pm_...) unless the request asked Stripe to expand
         * it into the full object, which this one does not - exactly the shape Auto Pay EMI needs
         * to store. customer is present only when createPaymentIntent's saveForFutureUse asked for
         * one; absent on every intent this class created before Auto Pay EMI existed.
         */
        out.paymentMethodId = str(body.get('payment_method'));
        out.customerId = str(body.get('customer'));
        /*
         * requires_capture is the expected end state for a manual-capture authorisation: the card
         * is authorised and the money is held. succeeded covers a method Stripe settles outright.
         * processing is what a confirmed ACH intent reports here instead of requires_capture - see
         * createBankPaymentIntent's header on why that method never has a manual-capture, held state
         * at all: Stripe auto-captures it the instant it confirms, and processing is just that
         * capture still clearing, exactly as PayForceStripeAdapter.HEALTHY_STATUSES already treats
         * it everywhere else in this class.
         */
        out.success = 'requires_capture'.equals(out.status) || 'succeeded'.equals(out.status)
            || 'processing'.equals(out.status);
        if (!out.success) {
            out.errorMessage = 'The payment was not completed.';
        }
        return out;
    }

    // ------------------------------------------------------------------ Auto Pay EMI

    /** What createCustomer hands back - just enough to attach a card to, nothing else. */
    public class CustomerResult {
        @AuraEnabled public Boolean success = false;
        @AuraEnabled public String customerId;
        @AuraEnabled public String errorMessage;
    }

    /** Mints a Stripe Customer to attach a saved card to. Holds no card data itself. */
    public static CustomerResult createCustomer(String namedCredential, String email) {
        CustomerResult out = new CustomerResult();
        Map<String, String> form = new Map<String, String>();
        if (String.isNotBlank(email)) {
            form.put('email', email);
        }
        form.put('description', 'GatewayForce Auto Pay EMI');

        HttpRequest request = new HttpRequest();
        request.setEndpoint(CALLOUT_PREFIX + namedCredential + PATH_CUSTOMERS);
        request.setMethod('POST');
        request.setHeader('Accept', 'application/json');
        request.setHeader('Content-Type', FORM_CONTENT_TYPE);
        request.setTimeout(TIMEOUT_MS);
        request.setBody(encode(form));

        HttpResponse response;
        try {
            response = new Http().send(request);
        } catch (System.CalloutException e) {
            out.errorMessage = truncate(scrub(e.getMessage()), MESSAGE_MAX);
            return out;
        }
        Map<String, Object> body = parse(response.getBody());
        if (body != null && body.get('error') instanceof Map<String, Object>) {
            out.errorMessage = truncate(scrub(str(((Map<String, Object>) body.get('error')).get('message'))), MESSAGE_MAX);
            return out;
        }
        if (response.getStatusCode() < 200 || response.getStatusCode() >= 300 || body == null) {
            out.errorMessage = truncate(scrub(response.getBody()), MESSAGE_MAX);
            return out;
        }
        out.customerId = str(body.get('id'));
        out.success = String.isNotBlank(out.customerId);
        return out;
    }

    /**
     * Charges a saved card with nobody at the browser - PayForceEmiAutoChargeBatch's one callout.
     *
     * off_session=true is what tells Stripe the payer is not present, so it must not attempt an
     * interactive 3DS challenge; if the card needs one anyway, Stripe answers with the intent stuck
     * at requires_action instead of throwing, which comes back here as success=false with that
     * status as the response code - PayForceEmiAutoChargeBatch reads it to write Auto_Charge_Error__c
     * and leave the instalment for the payer to pay by hand, exactly the manual fallback
     * PayForceAutoCapture already gives a card that could authorise but not auto-capture.
     *
     * capture_method=manual, matching every other charge in this class: PayForceAutoCapture.attempt
     * is what actually takes the money once this returns, so a capture that fails still leaves a
     * clean authorisation behind rather than nothing at all.
     */
    public static PayForceGatewayService.AuthResult chargeOffSession(
        String namedCredential, String customerId, String paymentMethodId,
        Decimal amount, String currencyCode, String idempotencyScope
    ) {
        Map<String, String> form = new Map<String, String>{
            'amount' => String.valueOf(minorUnits(amount, currencyCode)),
            'currency' => currencyCode.toLowerCase(),
            'customer' => customerId,
            'payment_method' => paymentMethodId,
            'capture_method' => 'manual',
            'confirm' => 'true',
            'off_session' => 'true',
            'description' => 'EMI instalment - Auto Pay'
        };
        return send(
            'POST',
            CALLOUT_PREFIX + namedCredential + PATH_INTENTS,
            encode(form),
            idempotencyKey(new List<String>{ 'emi-auto', idempotencyScope, currencyCode, String.valueOf(amount) })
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

    /**
     * Settles everything a PaymentIntent is holding, without being told how much that is.
     *
     * For the automatic capture that follows a checkout. Stripe captures the full authorised amount
     * when none is named, which is the point: the checkout may have reconciled its own figure
     * against an instalment selection, and the amount that must be taken is whatever the payer
     * actually authorised, not what this side believes they did.
     */
    public static PayForceGatewayService.AuthResult captureHeld(String namedCredential, String intentId) {
        return send(
            'POST',
            CALLOUT_PREFIX + namedCredential + PATH_INTENTS + '/' + intentId + '/capture',
            '',
            idempotencyKey(new List<String>{ 'capture', intentId, 'held' })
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
        return refund(namedCredential, intentId, amount, currencyCode, null);
    }

    /**
     * As above, with what had already been refunded folded into the idempotency key. Without it a second
     * refund of the same amount on the same PaymentIntent reused the first one's key and Stripe replayed
     * the first refund instead of making another - see PayForcePayPalAdapter.refundCapture's header for the
     * same fault found and measured there. A double click or a retry (same state) still replays.
     */
    public static PayForceGatewayService.AuthResult refund(
        String namedCredential, String intentId, Decimal amount, String currencyCode, String refundScope
    ) {
        Map<String, String> form = new Map<String, String>{
            'payment_intent' => intentId,
            'amount' => String.valueOf(minorUnits(amount, currencyCode))
        };
        List<String> keyParts = new List<String>{ 'refund', intentId, String.valueOf(amount) };
        if (String.isNotBlank(refundScope)) {
            keyParts.add(refundScope);
        }
        return send(
            'POST',
            CALLOUT_PREFIX + namedCredential + PATH_REFUNDS,
            encode(form),
            idempotencyKey(keyParts)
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
     * PayForceAutoCapture takes the money on the return leg, leaving Capture as the fallback.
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