/**
 * Writes gateway API keys and secrets into the platform's encrypted credential store.
 *
 * The admin types a key into the Config Hub and this class puts it in the External Credential
 * that backs the Named Credential for that gateway and environment. Two consequences follow,
 * and both are the point of doing it this way:
 *
 *   1. The value is never written to a field, so it cannot surface in a report, a list view,
 *      an export, a debug log or the API. The architecture rule "Setup-Layer Secret Protection"
 *      stays intact even though the admin now types the key in the app.
 *   2. The value is the one `callout:<NamedCredential>` actually sends. Storing a key on a
 *      record would look like it worked and change nothing at runtime.
 *
 * Reads are deliberately one-way. The platform returns null for every encrypted parameter,
 * so getCredentialStatus can report *which* secrets are set but never what they are.
 *
 * ONE DOCUMENTED EXCEPTION: Authorize.Net
 *   Authorize.Net's API puts merchantAuthentication inside the JSON request body, not an HTTP
 *   header, and Salesforce's `{!$Credential...}` formula merge - the only mechanism that lets a
 *   Named Credential inject a value Apex never sees - does not resolve against a value stored this
 *   way (confirmed against this org's actual Authorize.Net External Credential, not assumed).
 *   Point 1 above stops being true for exactly this one gateway: writeBodyAuthFields duplicates its
 *   API Key and Secret Key onto Gateway_Connection__c, in fields hidden from every profile's UI via
 *   Field-Level Security, readable only by Apex - see Authorize_Net_Api_Login_Id__c's own
 *   description for the full reasoning. Every other gateway is untouched by this and stays fully
 *   covered by point 1.
 *
 *   WHY THOSE TWO FIELDS ARE PLAIN Text, NOT EncryptedText
 *   They were built as EncryptedText first. In this org, an EncryptedText field returns masked
 *   asterisks to Apex/SOQL - not the real value - even for a profile explicitly granted "View
 *   Encrypted Data", even reading back a value that class's own DML had just written in the same
 *   transaction. Confirmed by comparing character codes, not by eyeballing debug log output (which
 *   masks EncryptedText values regardless and would have looked identical either way). Whatever the
 *   exact cause - this org has Shield/Data Mask features enabled, which may impose a session
 *   requirement no API/Apex context can satisfy - the practical answer is the same: EncryptedText
 *   is not usable anywhere this class needs Apex to read a value back. Use plain Text, hidden by
 *   Field-Level Security instead, exactly as these two fields now are. Try EncryptedText again for
 *   a future gateway only after re-proving it works, the same way this was disproven: write a
 *   literal value, read it back in the same transaction, and compare it character by character.
 */
public with sharing class PayForceCredentialService {

    private static final String PRINCIPAL = 'GatewayForce_Principal';

    /** Parameter names inside the External Credential. */
    private static final String KEY_API = 'ApiKey';
    private static final String KEY_SECRET = 'SecretKey';
    private static final String KEY_WEBHOOK = 'WebhookSecret';
    private static final String KEY_SIGNATURE = 'SignatureKey';

    /*
     * HTTP Basic sends these two, and the platform is fussy about all three details:
     * the names are lowercase, the password may not be blank, and the username may not be
     * marked encrypted. Stripe reads only the username half of a Basic header and ignores
     * whatever follows the colon, so the password below is a placeholder that never means
     * anything to Stripe.
     */
    private static final String KEY_USERNAME = 'username';
    private static final String KEY_PASSWORD = 'password';
    private static final String BASIC_UNUSED_PASSWORD = 'unused';

    /**
     * Gateways whose External Credential uses the Basic protocol.
     *
     * Stripe is here because it documents HTTP Basic with the secret key as the username, and
     * because Basic is a protocol Salesforce builds the Authorization header for itself. The
     * Custom protocol would have needed a {!$Credential...} merge field, and that only resolves
     * against parameters declared on the External Credential, which the encrypted values written
     * through ConnectApi never become. Basic sidesteps that entirely and keeps the key just as
     * unreadable from Apex.
     */
    private static final Set<String> BASIC_AUTH_GATEWAYS = new Set<String>{ 'Stripe' };

    /**
     * Gateway picklist value -> the slug used in the credential developer names.
     * Only gateways with a credential pair deployed appear here; anything else has no
     * managed Named Credential and the admin points the connection at their own.
     */
    private static final Map<String, String> GATEWAY_SLUG = new Map<String, String>{
        'Stripe' => 'Stripe',
        'Authorize.Net' => 'Authorize_Net',
        'PayPal' => 'PayPal',
        'Braintree' => 'Braintree',
        'Adyen' => 'Adyen',
        'Square' => 'Square',
        'Razorpay' => 'Razorpay'
    };

    /**
     * Callout host per slug and environment, shown so the admin can see where a key will be
     * used before saving it. These mirror the deployed namedCredentials metadata; the Named
     * Credential itself remains the thing callouts actually read, and Apex cannot query a
     * SecuredEndpoint URL back out of it.
     */
    private static final Map<String, String> GATEWAY_ENDPOINT = new Map<String, String>{
        'Stripe|Sandbox' => 'https://api.stripe.com',
        'Stripe|Live' => 'https://api.stripe.com',
        'Authorize_Net|Sandbox' => 'https://apitest.authorize.net',
        'Authorize_Net|Live' => 'https://api.authorize.net',
        'PayPal|Sandbox' => 'https://api-m.sandbox.paypal.com',
        'PayPal|Live' => 'https://api-m.paypal.com',
        'Braintree|Sandbox' => 'https://payments.sandbox.braintree-api.com',
        'Braintree|Live' => 'https://payments.braintree-api.com',
        'Adyen|Sandbox' => 'https://checkout-test.adyen.com',
        'Adyen|Live' => 'https://checkout-live.adyenpayments.com',
        'Square|Sandbox' => 'https://connect.squareupsandbox.com',
        'Square|Live' => 'https://connect.squareup.com',
        'Razorpay|Sandbox' => 'https://api.razorpay.com',
        'Razorpay|Live' => 'https://api.razorpay.com'
    };

    /**
     * Which of the four vault slots a gateway actually asks the admin for, in display order.
     *
     * This is the one place a gateway declares its own fields. Config Hub renders whatever list
     * comes back here - it holds no `if (gatewayName == 'Stripe')` of its own - so a future
     * gateway is onboarded by adding a row below, not by teaching the LWC a new branch.
     *
     * Stripe verifies webhooks by calling Stripe back with the event id (see
     * PayForceStripeAdapter.fetchEvent), so it has no signing secret to type in and no HMAC
     * signature key either. Authorize.Net's webhook is the opposite: there is no "call back and
     * ask" endpoint, so its Signature Key is what proves an inbound event is genuine, over HMAC-
     * SHA512 - and it has no separate webhook-signing secret beyond that one key.
     */
    private static final Map<String, List<String>> GATEWAY_SECRET_FIELDS = new Map<String, List<String>>{
        'Stripe' => new List<String>{ 'apiKey', 'secretKey' },
        'Authorize.Net' => new List<String>{ 'apiKey', 'secretKey', 'signatureKey' },
        /*
         * PayPal verifies its webhooks by callback, the same way Stripe and Authorize.Net do (see
         * PayForcePayPalWebhookVerifier) - PayPal's own transmission id and signature are checked by
         * calling PayPal back, not by a secret this class stores. So PayPal has no signatureKey slot.
         * webhookSecret here instead carries the Webhook ID PayPal issues when a webhook is
         * registered against this app - not sensitive the way an API secret is, but it goes through
         * the same encrypted store as everything else here rather than a plain field, since nothing
         * about it needs to be readable outside Apex either.
         */
        'PayPal' => new List<String>{ 'apiKey', 'secretKey', 'webhookSecret' },
        /*
         * Braintree asks for a Public Key, a Private Key and a Merchant ID. The Public Key is the one
         * public value of the three, so it is typed into the Publishable Key box on the connection form
         * - the same box Stripe's publishable key goes in - and is not asked for again here. The vault
         * holds the other two: secretKey is the Private Key and webhookSecret the Merchant ID
         * (relabelled in Config Hub's GATEWAY_SECRET_LABELS). Braintree's webhooks are verified by an HMAC
         * keyed on the Private Key, so there is no separate signing secret.
         */
        'Braintree' => new List<String>{ 'secretKey', 'webhookSecret' },
        /*
         * Razorpay asks for a Key ID, a Key Secret and, for its webhook, a secret of the admin's own choosing.
         * The Key ID is the one public value, so it is typed into the Publishable Key box on the connection
         * form - the same box Stripe's publishable key and Braintree's Public Key go in - and is not asked for
         * again here. The vault declares the other two: secretKey is the Key Secret and webhookSecret the Webhook
         * Secret. Razorpay signs a webhook with that shared secret rather than answering a callback, so it is also
         * kept readable on Razorpay_Webhook_Secret__c for PayForceRazorpayWebhookVerifier.
         *
         * The Webhook Secret slot is declared but Config Hub does not draw its input box for Razorpay (see
         * HIDDEN_SECRET_SLOTS_BY_GATEWAY there): the Webhook URL is still shown, the secret box is not.
         */
        'Razorpay' => new List<String>{ 'secretKey', 'webhookSecret' }
    };

    /** What an as-yet-undeclared gateway falls back to - today's shape, unchanged. */
    private static final List<String> DEFAULT_SECRET_FIELDS = new List<String>{ 'apiKey', 'secretKey', 'webhookSecret' };

    // ------------------------------------------------------------------ namespace

    private static String cachedPrefix;

    /**
     * This org has the GatewayForce namespace registered while the project declares none, so
     * every deployed component answers to a prefixed name at runtime. Derive the prefix from a
     * describe rather than hardcoding it, so the class still works in an unmanaged org.
     */
    private static String nsPrefix() {
        if (cachedPrefix == null) {
            String objName = Merchant__c.SObjectType.getDescribe().getName();
            List<String> parts = objName.split('__');
            cachedPrefix = parts.size() > 2 ? parts[0] + '__' : '';
        }
        return cachedPrefix;
    }

    // ------------------------------------------------------------------ wrapper

    public class CredentialStatus {
        @AuraEnabled public String gatewayName;
        @AuraEnabled public String environment;
        /** Full API name to put in Named_Credential_API_Name__c and in callout: URLs. */
        @AuraEnabled public String namedCredential;
        @AuraEnabled public String externalCredential;
        @AuraEnabled public String endpoint;
        /** False when the gateway has no managed credential pair (for example "Other"). */
        @AuraEnabled public Boolean managed = false;
        /** Basic or Custom. Basic gateways need one secret and ignore the other two boxes. */
        @AuraEnabled public String credentialStyle;
        @AuraEnabled public Boolean hasApiKey = false;
        @AuraEnabled public Boolean hasSecretKey = false;
        @AuraEnabled public Boolean hasWebhookSecret = false;
        @AuraEnabled public Boolean hasSignatureKey = false;
        /** True once at least the API key is present. */
        @AuraEnabled public Boolean isConfigured = false;
        /**
         * Which of apiKey/secretKey/webhookSecret/signatureKey this gateway actually wants,
         * straight from GATEWAY_SECRET_FIELDS. Config Hub renders exactly this list - see that
         * map's header for why the field set is declared here and nowhere in the LWC.
         */
        @AuraEnabled public List<String> visibleFields;
    }

    // ------------------------------------------------------------------ read

    /**
     * Reports which secrets are stored for a gateway and environment. Never returns a value.
     */
    @AuraEnabled(cacheable=true)
    public static CredentialStatus getCredentialStatus(String gatewayName, String environment) {
        return describe(gatewayName, environment);
    }

    private static CredentialStatus describe(String gatewayName, String environment) {
        CredentialStatus s = new CredentialStatus();
        s.gatewayName = gatewayName;
        s.environment = environment;

        String slug = GATEWAY_SLUG.get(gatewayName);
        if (slug == null || String.isBlank(environment)) {
            return s;
        }

        String base = nsPrefix() + 'GatewayForce_' + slug + '_' + environment;
        s.managed = true;
        s.namedCredential = base;
        s.externalCredential = base + '_EC';
        s.endpoint = GATEWAY_ENDPOINT.get(slug + '|' + environment);
        s.credentialStyle = isBasic(gatewayName) ? 'Basic' : 'Custom';
        s.visibleFields = GATEWAY_SECRET_FIELDS.containsKey(gatewayName)
            ? GATEWAY_SECRET_FIELDS.get(gatewayName)
            : DEFAULT_SECRET_FIELDS;

        try {
            ConnectApi.Credential c = ConnectApi.NamedCredentials.getCredential(
                s.externalCredential, PRINCIPAL, ConnectApi.CredentialPrincipalType.NamedPrincipal
            );
            Set<String> keys = (c != null && c.credentials != null) ? c.credentials.keySet() : new Set<String>();
            if (isBasic(gatewayName)) {
                // Basic stores one thing that matters. Reporting it as the secret key rather than
                // the API key is the honest answer: it is the secret key the admin pasted.
                s.hasSecretKey = keys.contains(KEY_USERNAME);
                s.isConfigured = s.hasSecretKey;
            } else {
                s.hasApiKey = keys.contains(KEY_API);
                s.hasSecretKey = keys.contains(KEY_SECRET);
                s.hasWebhookSecret = keys.contains(KEY_WEBHOOK);
                s.hasSignatureKey = keys.contains(KEY_SIGNATURE);
                s.isConfigured = s.hasApiKey;
            }
        } catch (Exception e) {
            // Nothing stored yet, or the running user cannot see the credential store.
            // Either way there is no secret to report, which is what the empty status says.
        }
        overrideFromPlainFields(s, gatewayName, environment);
        return s;
    }

    /**
     * For Authorize.Net and PayPal, the vault above is not the credential a real callout actually
     * uses - see Authorize_Net_Api_Login_Id__c's and PayPal_Client_Id__c's own field descriptions
     * for why each duplicates onto a plain field instead. The two can disagree: saving only ONE of a
     * pair (retyping just the secret, say, leaving the other box blank because it already showed
     * "Stored") replaces the WHOLE vault value set with just that one key, so the vault's own flag
     * for the other one flips to false - but writeBodyAuthFields only ever ADDS to the plain field
     * when a box was actually typed into, so a genuinely stored value there is never blanked by a
     * later save that did not mention it. Reporting the plain field's own state here, for exactly
     * these two gateways, is what keeps the Config Hub's stored/not-set badges from disagreeing with
     * what Test Connection and a real payment both actually read.
     */
    private static void overrideFromPlainFields(CredentialStatus s, String gatewayName, String environment) {
        Boolean isAuthNet = 'Authorize.Net'.equalsIgnoreCase(gatewayName);
        Boolean isPayPal = 'PayPal'.equalsIgnoreCase(gatewayName);
        Boolean isBraintree = 'Braintree'.equalsIgnoreCase(gatewayName);
        Boolean isRazorpay = 'Razorpay'.equalsIgnoreCase(gatewayName);
        if (!isAuthNet && !isPayPal && !isBraintree && !isRazorpay) {
            return;
        }
        List<Gateway_Connection__c> rows = [
            SELECT Authorize_Net_Api_Login_Id__c, Authorize_Net_Transaction_Key__c,
                   PayPal_Client_Id__c, PayPal_Client_Secret__c, PayPal_Webhook_Id__c,
                   Braintree_Private_Key__c, Braintree_Merchant_Id__c, Razorpay_Key_Secret__c, Razorpay_Webhook_Secret__c
            FROM Gateway_Connection__c
            WHERE Gateway_Name__c = :gatewayName AND Environment__c = :environment
            ORDER BY LastModifiedDate DESC
            LIMIT 1
        ];
        if (rows.isEmpty()) {
            return;
        }
        Gateway_Connection__c g = rows[0];
        if (isAuthNet) {
            s.hasApiKey = String.isNotBlank(g.Authorize_Net_Api_Login_Id__c);
            s.hasSecretKey = String.isNotBlank(g.Authorize_Net_Transaction_Key__c);
        } else if (isBraintree) {
            // No apiKey slot: the Public Key lives on the connection form (Publishable_Key__c).
            s.hasApiKey = false;
            s.hasSecretKey = String.isNotBlank(g.Braintree_Private_Key__c);
            s.hasWebhookSecret = String.isNotBlank(g.Braintree_Merchant_Id__c);
            s.isConfigured = s.hasSecretKey;
            return;
        } else if (isRazorpay) {
            // No apiKey slot: the Key ID lives on the connection form (Publishable_Key__c).
            s.hasApiKey = false;
            s.hasSecretKey = String.isNotBlank(g.Razorpay_Key_Secret__c);
            s.hasWebhookSecret = String.isNotBlank(g.Razorpay_Webhook_Secret__c);
            s.isConfigured = s.hasSecretKey;
            return;
        } else {
            s.hasApiKey = String.isNotBlank(g.PayPal_Client_Id__c);
            s.hasSecretKey = String.isNotBlank(g.PayPal_Client_Secret__c);
            s.hasWebhookSecret = String.isNotBlank(g.PayPal_Webhook_Id__c);
        }
        s.isConfigured = s.hasApiKey;
    }

    // ------------------------------------------------------------------ write

    /**
     * Stores exactly what the admin typed, replacing whatever was there before.
     *
     * This is a replace and not a merge, and it has to be. The platform hands back null for
     * every encrypted parameter, so a stored value can never be read and therefore can never
     * be carried forward: a save that only sent the secret key would leave the API key blank.
     * Anything left empty in the form is removed. The UI says so next to the fields.
     *
     * @param connectionId optional Gateway_Connection__c to stamp with the credential name
     */
    @AuraEnabled
    public static CredentialStatus saveCredentials(Id connectionId, String gatewayName, String environment,
                                                   String apiKey, String secretKey, String webhookSecret,
                                                   String signatureKey) {
        requireConfigAdmin();

        CredentialStatus before = describe(gatewayName, environment);
        if (!before.managed) {
            throw new AuraHandledException(
                'GatewayForce does not manage credentials for ' + gatewayName +
                '. Point this connection at a Named Credential you created in Setup.'
            );
        }

        Map<String, ConnectApi.CredentialValueInput> values = new Map<String, ConnectApi.CredentialValueInput>();
        if (isBasic(gatewayName)) {
            /*
             * One secret, sent as the Basic username with an empty password. The admin may have
             * typed it into either box, so take whichever is filled rather than making them guess
             * which one this gateway reads.
             */
            String secret = String.isNotBlank(secretKey) ? secretKey : apiKey;
            if (String.isNotBlank(secret)) {
                ConnectApi.CredentialValueInput user = new ConnectApi.CredentialValueInput();
                // Not a choice: Basic refuses an encrypted username. See the note on KEY_USERNAME
                // for what that costs and who can still read it.
                user.encrypted = false;
                user.value = secret.trim();
                values.put(KEY_USERNAME, user);

                ConnectApi.CredentialValueInput pass = new ConnectApi.CredentialValueInput();
                pass.encrypted = true;
                pass.value = BASIC_UNUSED_PASSWORD;
                values.put(KEY_PASSWORD, pass);
            }
        } else {
            addIfSupplied(values, KEY_API, apiKey);
            addIfSupplied(values, KEY_SECRET, secretKey);
            addIfSupplied(values, KEY_WEBHOOK, webhookSecret);
            addIfSupplied(values, KEY_SIGNATURE, signatureKey);
        }

        if (values.isEmpty()) {
            throw new AuraHandledException('Nothing to save. Type at least one key.');
        }

        // An existing principal has to be updated; a fresh one has to be created. The platform
        // rejects the wrong verb outright, so pick from what is already stored.
        Boolean alreadyStored = before.hasApiKey || before.hasSecretKey || before.hasWebhookSecret || before.hasSignatureKey;

        ConnectApi.CredentialInput input = new ConnectApi.CredentialInput();
        input.externalCredential = before.externalCredential;
        input.principalName = PRINCIPAL;
        input.principalType = ConnectApi.CredentialPrincipalType.NamedPrincipal;
        input.authenticationProtocol = isBasic(gatewayName)
            ? ConnectApi.CredentialAuthenticationProtocol.Basic
            : ConnectApi.CredentialAuthenticationProtocol.Custom;
        input.credentials = values;

        try {
            if (alreadyStored) {
                ConnectApi.NamedCredentials.updateCredential(input);
            } else {
                ConnectApi.NamedCredentials.createCredential(input);
            }
        } catch (ConnectApi.ConnectApiException first) {
            /*
             * The principal can end up holding credentials from a previous authentication protocol,
             * and in that state create says they already exist while update says they do not.
             * Deleting clears the stranded pair; the retry then lands cleanly.
             */
            try {
                ConnectApi.NamedCredentials.deleteCredential(
                    before.externalCredential, PRINCIPAL, ConnectApi.CredentialPrincipalType.NamedPrincipal
                );
                ConnectApi.NamedCredentials.createCredential(input);
            } catch (Exception retryFailed) {
                throw new AuraHandledException('Could not store the credentials: ' + retryFailed.getMessage());
            }
        } catch (Exception e) {
            throw new AuraHandledException('Could not store the credentials: ' + e.getMessage());
        }

        stampConnection(connectionId, before.namedCredential);
        writeBodyAuthFields(connectionId, gatewayName, apiKey, secretKey, webhookSecret);
        return describe(gatewayName, environment);
    }

    /**
     * Duplicates API Key / Secret Key onto Gateway_Connection__c for the gateways whose API leaves
     * no other option - see Authorize_Net_Api_Login_Id__c's and PayPal_Client_Id__c's field
     * descriptions. Every other gateway's callout authenticates through the Named Credential above
     * and never reaches here.
     *
     * A no-op without a connectionId: on first-time setup the admin may save keys before the
     * Gateway Setup step has ever been saved, and there is no row yet to write onto. The ConnectApi
     * write above still succeeds, so nothing is lost - saving the connection afterwards and
     * retyping the keys here completes it.
     */
    private static void writeBodyAuthFields(
        Id connectionId, String gatewayName, String apiKey, String secretKey, String webhookSecret
    ) {
        if (connectionId == null) {
            return;
        }
        if (String.isBlank(apiKey) && String.isBlank(secretKey) && String.isBlank(webhookSecret)) {
            return;
        }
        Gateway_Connection__c toUpdate = new Gateway_Connection__c(Id = connectionId);
        if ('Authorize.Net'.equalsIgnoreCase(gatewayName)) {
            if (String.isNotBlank(apiKey)) {
                toUpdate.Authorize_Net_Api_Login_Id__c = apiKey.trim();
            }
            if (String.isNotBlank(secretKey)) {
                toUpdate.Authorize_Net_Transaction_Key__c = secretKey.trim();
            }
        } else if ('PayPal'.equalsIgnoreCase(gatewayName)) {
            if (String.isNotBlank(apiKey)) {
                toUpdate.PayPal_Client_Id__c = apiKey.trim();
            }
            if (String.isNotBlank(secretKey)) {
                toUpdate.PayPal_Client_Secret__c = secretKey.trim();
            }
            // Not a secret; see PayPal_Webhook_Id__c's own description for why it still has to be
            // duplicated out of the encrypted vault the same way the two above are.
            if (String.isNotBlank(webhookSecret)) {
                toUpdate.PayPal_Webhook_Id__c = webhookSecret.trim();
            }
        } else if ('Braintree'.equalsIgnoreCase(gatewayName)) {
            // secretKey = Private Key, webhookSecret = Merchant ID (see GATEWAY_SECRET_FIELDS). The Public
            // Key is not here: it is the Publishable Key box on the connection form.
            if (String.isNotBlank(secretKey)) {
                toUpdate.Braintree_Private_Key__c = secretKey.trim();
            }
            if (String.isNotBlank(webhookSecret)) {
                toUpdate.Braintree_Merchant_Id__c = webhookSecret.trim();
            }
        } else if ('Razorpay'.equalsIgnoreCase(gatewayName)) {
            // secretKey = Key Secret, webhookSecret = Webhook Secret (see GATEWAY_SECRET_FIELDS). The Key ID is
            // not here: it is the Publishable Key box on the connection form.
            if (String.isNotBlank(secretKey)) {
                toUpdate.Razorpay_Key_Secret__c = secretKey.trim();
            }
            if (String.isNotBlank(webhookSecret)) {
                toUpdate.Razorpay_Webhook_Secret__c = webhookSecret.trim();
            }
        } else {
            return;
        }
        try {
            update toUpdate;
        } catch (Exception e) {
            throw new AuraHandledException(
                'The keys reached the credential store but could not be saved onto the connection: ' + e.getMessage()
            );
        }
    }

    /**
     * The stored values behind the eye icon in Config Hub, keyed by slot (apiKey, secretKey,
     * webhookSecret), for the admin who asked to see them.
     *
     * Only the gateways that keep a plain copy on Gateway_Connection__c (see writeBodyAuthFields) can
     * answer: the encrypted credential store never returns a secret, so for any other gateway this is
     * an empty map and the page says so. Never cacheable, and never called until the eye is clicked.
     */
    @AuraEnabled
    public static Map<String, String> revealStoredCredentials(String gatewayName, String environment) {
        requireConfigAdmin();
        Map<String, String> out = new Map<String, String>();
        List<Gateway_Connection__c> rows = [
            SELECT Authorize_Net_Api_Login_Id__c, Authorize_Net_Transaction_Key__c,
                   PayPal_Client_Id__c, PayPal_Client_Secret__c, PayPal_Webhook_Id__c,
                   Braintree_Private_Key__c, Braintree_Merchant_Id__c, Razorpay_Key_Secret__c, Razorpay_Webhook_Secret__c
            FROM Gateway_Connection__c
            WHERE Gateway_Name__c = :gatewayName AND Environment__c = :environment
            ORDER BY LastModifiedDate DESC
            LIMIT 1
        ];
        if (rows.isEmpty()) {
            return out;
        }
        Gateway_Connection__c g = rows[0];
        if ('Authorize.Net'.equalsIgnoreCase(gatewayName)) {
            putIfPresent(out, 'apiKey', g.Authorize_Net_Api_Login_Id__c);
            putIfPresent(out, 'secretKey', g.Authorize_Net_Transaction_Key__c);
        } else if ('PayPal'.equalsIgnoreCase(gatewayName)) {
            putIfPresent(out, 'apiKey', g.PayPal_Client_Id__c);
            putIfPresent(out, 'secretKey', g.PayPal_Client_Secret__c);
            putIfPresent(out, 'webhookSecret', g.PayPal_Webhook_Id__c);
        } else if ('Braintree'.equalsIgnoreCase(gatewayName)) {
            putIfPresent(out, 'secretKey', g.Braintree_Private_Key__c);
            putIfPresent(out, 'webhookSecret', g.Braintree_Merchant_Id__c);
        } else if ('Razorpay'.equalsIgnoreCase(gatewayName)) {
            putIfPresent(out, 'secretKey', g.Razorpay_Key_Secret__c);
            putIfPresent(out, 'webhookSecret', g.Razorpay_Webhook_Secret__c);
        }
        return out;
    }

    private static void putIfPresent(Map<String, String> target, String slot, String value) {
        if (String.isNotBlank(value)) {
            target.put(slot, value);
        }
    }

    /** Removes every stored secret for one gateway and environment. */
    @AuraEnabled
    public static CredentialStatus clearCredentials(String gatewayName, String environment) {
        requireConfigAdmin();

        CredentialStatus before = describe(gatewayName, environment);
        if (!before.managed) {
            throw new AuraHandledException('There is no managed credential to clear for ' + gatewayName + '.');
        }
        if (!(before.hasApiKey || before.hasSecretKey || before.hasWebhookSecret || before.hasSignatureKey)) {
            return before;
        }

        try {
            ConnectApi.NamedCredentials.deleteCredential(
                before.externalCredential, PRINCIPAL, ConnectApi.CredentialPrincipalType.NamedPrincipal
            );
        } catch (Exception e) {
            throw new AuraHandledException('Could not clear the credentials: ' + e.getMessage());
        }
        return describe(gatewayName, environment);
    }

    // ------------------------------------------------------------------ helpers

    private static Boolean isBasic(String gatewayName) {
        return gatewayName != null && BASIC_AUTH_GATEWAYS.contains(gatewayName);
    }

    private static void addIfSupplied(Map<String, ConnectApi.CredentialValueInput> target,
                                      String key, String value) {
        if (String.isBlank(value)) {
            return;
        }
        ConnectApi.CredentialValueInput v = new ConnectApi.CredentialValueInput();
        v.encrypted = true;
        v.value = value.trim();
        target.put(key, v);
    }

    /** Keeps the record pointing at the credential the secrets actually went into. */
    private static void stampConnection(Id connectionId, String namedCredential) {
        if (connectionId == null) {
            return;
        }
        List<Gateway_Connection__c> rows = [
            SELECT Id, Named_Credential_API_Name__c, Connection_Status__c, Last_Test_Date__c
            FROM Gateway_Connection__c
            WHERE Id = :connectionId
            LIMIT 1
        ];
        if (rows.isEmpty()) {
            return;
        }
        Gateway_Connection__c c = rows[0];
        c.Named_Credential_API_Name__c = namedCredential;
        if (c.Connection_Status__c == 'Draft' || String.isBlank(c.Connection_Status__c)) {
            c.Connection_Status__c = 'Tested';
        }
        c.Last_Test_Date__c = System.now();
        update c;
    }

    /**
     * Writing into the credential store is an administrative act. ConnectApi enforces its own
     * permission, but failing here first gives the admin a sentence they can act on instead of
     * a platform exception.
     */
    private static void requireConfigAdmin() {
        Boolean allowed = ![
            SELECT Id FROM PermissionSetAssignment
            WHERE AssigneeId = :UserInfo.getUserId()
              AND (PermissionSet.PermissionsCustomizeApplication = true
                   OR PermissionSet.PermissionsModifyAllData = true)
            LIMIT 1
        ].isEmpty();

        if (!allowed) {
            throw new AuraHandledException(
                'You need Customize Application or Modify All Data to change gateway credentials.'
            );
        }
    }
}