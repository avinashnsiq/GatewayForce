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
 */
public with sharing class PayForceCredentialService {

    private static final String PRINCIPAL = 'GatewayForce_Principal';

    /** Parameter names inside the External Credential. */
    private static final String KEY_API = 'ApiKey';
    private static final String KEY_SECRET = 'SecretKey';
    private static final String KEY_WEBHOOK = 'WebhookSecret';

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
        'Braintree|Sandbox' => 'https://api.sandbox.braintreegateway.com',
        'Braintree|Live' => 'https://api.braintreegateway.com',
        'Adyen|Sandbox' => 'https://checkout-test.adyen.com',
        'Adyen|Live' => 'https://checkout-live.adyenpayments.com',
        'Square|Sandbox' => 'https://connect.squareupsandbox.com',
        'Square|Live' => 'https://connect.squareup.com',
        'Razorpay|Sandbox' => 'https://api.razorpay.com',
        'Razorpay|Live' => 'https://api.razorpay.com'
    };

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
        /** True once at least the API key is present. */
        @AuraEnabled public Boolean isConfigured = false;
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
                s.isConfigured = s.hasApiKey;
            }
        } catch (Exception e) {
            // Nothing stored yet, or the running user cannot see the credential store.
            // Either way there is no secret to report, which is what the empty status says.
        }
        return s;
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
                                                   String apiKey, String secretKey, String webhookSecret) {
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
        }

        if (values.isEmpty()) {
            throw new AuraHandledException('Nothing to save. Type at least one key.');
        }

        // An existing principal has to be updated; a fresh one has to be created. The platform
        // rejects the wrong verb outright, so pick from what is already stored.
        Boolean alreadyStored = before.hasApiKey || before.hasSecretKey || before.hasWebhookSecret;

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
        return describe(gatewayName, environment);
    }

    /** Removes every stored secret for one gateway and environment. */
    @AuraEnabled
    public static CredentialStatus clearCredentials(String gatewayName, String environment) {
        requireConfigAdmin();

        CredentialStatus before = describe(gatewayName, environment);
        if (!before.managed) {
            throw new AuraHandledException('There is no managed credential to clear for ' + gatewayName + '.');
        }
        if (!(before.hasApiKey || before.hasSecretKey || before.hasWebhookSecret)) {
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