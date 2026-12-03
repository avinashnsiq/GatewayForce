/**
 * PayForceConfigController
 * ------------------------
 * Backs the Configuration Hub wizard: gateway setup, site configuration, profiles and permissions,
 * payment methods, and the go-live check.
 *
 * SETUP STATE IS COMPUTED, NEVER STORED
 *   Every flag in SetupState is derived from real data at read time. A stored "step 3 complete"
 *   checkbox goes stale the moment somebody deletes the gateway it was describing, and then the
 *   wizard cheerfully tells you that you are ready to take money when you are not. The cost is a
 *   handful of count queries; the benefit is that the wizard cannot lie.
 *
 * SINGLE ACTIVE GATEWAY
 *   This class never enforces that rule itself. GatewayConnectionTriggerHandler owns it, and
 *   saveGateway simply lets the DML fail and surfaces the trigger's own addError text to the user
 *   unchanged. Two places enforcing the same invariant is how they drift apart.
 *
 * Field API names were read from the object metadata under objects/.
 */
public with sharing class PayForceConfigController {
    // ------------------------------------------------------------------ wrappers

    public class SetupState {
        @AuraEnabled public Id merchantId;
        @AuraEnabled public String merchantName;
        @AuraEnabled public Boolean gatewayConfigured;
        @AuraEnabled public Boolean siteConfigured;
        @AuraEnabled public Boolean permissionsConfigured;
        @AuraEnabled public Boolean methodsConfigured;
        @AuraEnabled public Boolean componentDeployed;
        @AuraEnabled public Boolean testPaymentDone;
        @AuraEnabled public Boolean isLive;
        @AuraEnabled public Integer completedSteps;
        @AuraEnabled public Integer totalSteps;
        @AuraEnabled public List<String> goLiveBlockers;
    }

    public class ConnectionTestResult {
        @AuraEnabled public Boolean success;
        @AuraEnabled public Integer statusCode;
        @AuraEnabled public String message;
    }

    /**
     * Rows handed to the LWC are ALWAYS wrappers, never raw SObjects.
     * This org carries the GatewayForce namespace, so a raw SObject serialises to the client with
     * namespaced keys - GatewayForce__Gateway_Name__c - while the template asks for
     * Gateway_Name__c and silently renders nothing. Wrappers keep the client contract stable
     * whether or not the org is namespaced.
     */
    public class GatewayRow {
        @AuraEnabled public Id id;
        @AuraEnabled public String name;
        @AuraEnabled public String gatewayName;
        @AuraEnabled public String environment;
        @AuraEnabled public String connectionStatus;
        @AuraEnabled public String namedCredential;
        @AuraEnabled public Boolean isActive;
        @AuraEnabled public Boolean isDefault;
        @AuraEnabled public Decimal routingPriority;
        @AuraEnabled public Datetime lastTestDate;
        @AuraEnabled public String merchantAccountId;
        /** The gateway's public key. Safe to send to a browser; the secret one never leaves Apex. */
        @AuraEnabled public String publishableKey;

        private GatewayRow(Gateway_Connection__c g) {
            this.id = g.Id;
            this.name = g.Name;
            this.gatewayName = g.Gateway_Name__c;
            this.environment = g.Environment__c;
            this.connectionStatus = g.Connection_Status__c;
            this.namedCredential = g.Named_Credential_API_Name__c;
            this.isActive = g.Is_Active__c;
            this.isDefault = g.Is_Default__c;
            this.routingPriority = g.Routing_Priority__c;
            this.lastTestDate = g.Last_Test_Date__c;
            this.merchantAccountId = g.Merchant_Account_ID__c;
            this.publishableKey = g.Publishable_Key__c;
        }
    }

    /**
     * One site configuration, flattened.
     *
     * A wrapper rather than the SObject itself because this org is namespaced: a raw
     * Site_Configuration__c reaches the browser with every custom field prefixed
     * (GatewayForce__Site_Name__c), so a client reading Site_Name__c silently gets undefined
     * rather than an error. Every other read on this controller already returns a wrapper.
     */
    public class SiteRow {
        @AuraEnabled public Id id;
        @AuraEnabled public String name;
        @AuraEnabled public String siteName;
        @AuraEnabled public String siteUrl;
        @AuraEnabled public String experienceSiteName;
        @AuraEnabled public String checkoutLayout;
        @AuraEnabled public Boolean isActive;
        @AuraEnabled public Boolean guestAccessEnabled;
        @AuraEnabled public Boolean communityAccessEnabled;

        private SiteRow(Site_Configuration__c c) {
            this.id = c.Id;
            this.name = c.Name;
            this.siteName = c.Site_Name__c;
            this.siteUrl = c.Site_URL__c;
            this.experienceSiteName = c.Experience_Site_Name__c;
            this.checkoutLayout = c.Checkout_Layout__c;
            this.isActive = c.Is_Active__c;
            this.guestAccessEnabled = c.Guest_Access_Enabled__c;
            this.communityAccessEnabled = c.Community_Access_Enabled__c;
        }
    }

    public class MethodRow {
        @AuraEnabled public Id id;
        @AuraEnabled public String name;
        @AuraEnabled public String methodType;
        @AuraEnabled public String displayLabel;
        @AuraEnabled public String gatewayName;
        @AuraEnabled public Boolean isEnabled;
        @AuraEnabled public Decimal displayOrder;
        @AuraEnabled public Decimal minAmount;
        @AuraEnabled public Decimal maxAmount;
        @AuraEnabled public String description;

        /* A catalogue entry the merchant has never switched on, so there is no row behind it. */
        private MethodRow(String type) {
            this.methodType = type;
            this.displayLabel = type;
            this.isEnabled = false;
        }

        private MethodRow(Payment_Method__c m) {
            this.id = m.Id;
            this.name = m.Name;
            this.methodType = m.Method_Type__c;
            this.displayLabel = m.Display_Label__c;
            this.gatewayName = (m.Gateway_Connection__r == null) ? null : m.Gateway_Connection__r.Name;
            this.isEnabled = m.Is_Enabled__c;
            this.displayOrder = m.Display_Order__c;
            this.minAmount = m.Min_Amount__c;
            this.maxAmount = m.Max_Amount__c;
            this.description = m.Description__c;
        }
    }

    public class MappingRow {
        @AuraEnabled public String developerName;
        @AuraEnabled public String label;
        @AuraEnabled public String objectApiName;
        @AuraEnabled public String amountField;
        @AuraEnabled public String referenceField;

        private MappingRow(Payment_Object_Mapping__c m) {
            this.developerName = m.Id;
            this.label = m.Name;
            this.objectApiName = m.Object_API_Name__c;
            this.amountField = m.Amount_Field_API_Name__c;
            this.referenceField = m.Reference_Field_API_Name__c;
        }
    }

    public class ObjectOption {
        @AuraEnabled public String apiName;
        @AuraEnabled public String label;
        @AuraEnabled public Boolean isCustom;

        private ObjectOption(String apiName, String label, Boolean isCustom) {
            this.apiName = apiName;
            this.label = label;
            this.isCustom = isCustom;
        }
    }

    // ------------------------------------------------------------------ setup state

    @AuraEnabled(cacheable=true)
    public static SetupState getSetupState(Id merchantId) {
        try {
            SetupState s = new SetupState();
            s.totalSteps = 6;

            Merchant__c m = resolveMerchant(merchantId);
            if (m == null) {
                s.gatewayConfigured = false;
                s.siteConfigured = false;
                s.permissionsConfigured = false;
                s.methodsConfigured = false;
                s.componentDeployed = false;
                s.testPaymentDone = false;
                s.isLive = false;
                s.completedSteps = 0;
                s.goLiveBlockers = new List<String>{ 'No merchant record exists yet. Create one to begin setup.' };
                return s;
            }

            s.merchantId = m.Id;
            s.merchantName = m.Name;

            // One query per fact, six in total, none of them growing with data volume.
            s.gatewayConfigured = [
                SELECT COUNT() FROM Gateway_Connection__c WHERE Merchant__c = :m.Id AND Is_Active__c = TRUE
            ] > 0;

            /*
             * A name, not merely a row. The hub prints the site name beside this flag, so counting
             * bare rows made a section report "Done" above a line that had nothing to say.
             */
            s.siteConfigured = [
                SELECT COUNT()
                FROM Site_Configuration__c
                WHERE Merchant__c = :m.Id AND Is_Active__c = TRUE AND Site_Name__c != NULL
            ] > 0;

            s.methodsConfigured = [
                SELECT COUNT() FROM Payment_Method__c WHERE Merchant__c = :m.Id AND Is_Enabled__c = TRUE
            ] > 0;

            s.testPaymentDone = [SELECT COUNT() FROM Payment__c WHERE Merchant__c = :m.Id] > 0;

            s.isLive = [
                SELECT COUNT()
                FROM Gateway_Connection__c
                WHERE Merchant__c = :m.Id AND Is_Active__c = TRUE AND Environment__c = 'Live'
            ] > 0;

            /*
             * Anybody holding any GatewayForce set counts, and one is enough.
             *
             * This used to require more than one assignment on Full Access alone, so a merchant
             * with a working admin read "Nobody has access yet" directly above a panel listing
             * that admin by name.
             */
            s.permissionsConfigured = [
                SELECT COUNT()
                FROM PermissionSetAssignment
                WHERE PermissionSet.Name LIKE 'PayForce%' AND PermissionSet.IsOwnedByProfile = FALSE
            ] > 0;

            s.componentDeployed = !getObjectMappings().isEmpty();

            Integer done = 0;
            for (Boolean b : new List<Boolean>{
                s.gatewayConfigured, s.siteConfigured, s.permissionsConfigured,
                s.methodsConfigured, s.componentDeployed, s.testPaymentDone
            }) {
                if (b == true) {
                    done++;
                }
            }
            s.completedSteps = done;

            s.goLiveBlockers = new List<String>();
            if (!s.gatewayConfigured) {
                s.goLiveBlockers.add('No gateway connection is active for this merchant.');
            }
            if (!s.siteConfigured) {
                s.goLiveBlockers.add('No site configuration is active, so the checkout has no branding.');
            }
            if (!s.methodsConfigured) {
                s.goLiveBlockers.add('No payment method is enabled, so a payer would have nothing to choose.');
            }
            if (!s.componentDeployed) {
                s.goLiveBlockers.add('No object mapping is enabled, so payment links cannot be generated from a record.');
            }
            if (!s.testPaymentDone) {
                s.goLiveBlockers.add('No test payment has been taken. Run one before going live.');
            }
            if (m.Subscription_Status__c != 'Active') {
                s.goLiveBlockers.add('The merchant subscription is ' + m.Subscription_Status__c + ', not Active.');
            }
            return s;
        } catch (Exception e) {
            throw asUserError(e, 'The setup state could not be loaded.');
        }
    }

    // ------------------------------------------------------------------ merchants

    @AuraEnabled(cacheable=true)
    public static List<MerchantOption> getMerchants() {
        List<MerchantOption> options = new List<MerchantOption>();
        for (Merchant__c m : [
            SELECT Id, Name, Subscription_Status__c, Pricing_Tier__c, Default_Currency__c
            FROM Merchant__c
            ORDER BY Name
            LIMIT 200
        ]) {
            MerchantOption o = new MerchantOption();
            o.id = m.Id;
            o.name = m.Name;
            o.subscriptionStatus = m.Subscription_Status__c;
            o.pricingTier = m.Pricing_Tier__c;
            o.currencyCode = m.Default_Currency__c;
            options.add(o);
        }
        return options;
    }

    public class MerchantOption {
        @AuraEnabled public Id id;
        @AuraEnabled public String name;
        @AuraEnabled public String subscriptionStatus;
        @AuraEnabled public String pricingTier;
        @AuraEnabled public String currencyCode;
    }

    // ------------------------------------------------------------------ gateways

    @AuraEnabled(cacheable=true)
    public static List<GatewayRow> getGateways(Id merchantId) {
        List<GatewayRow> rows = new List<GatewayRow>();
        for (Gateway_Connection__c g : [
            SELECT Id, Name, Merchant__c, Gateway_Name__c, Environment__c, Connection_Status__c,
                   Is_Active__c, Is_Default__c, Routing_Priority__c, Named_Credential_API_Name__c,
                   Publishable_Key__c,
                   Last_Test_Date__c, Merchant_Account_ID__c
            FROM Gateway_Connection__c
            WHERE Merchant__c = :merchantId
            ORDER BY Is_Active__c DESC, Routing_Priority__c NULLS LAST, Name
            LIMIT 200
        ]) {
            rows.add(new GatewayRow(g));
        }
        return rows;
    }

    /** Where PayForceWebhookResourceGuest actually listens - see that class for why the path is fixed.
     *  The one URL a merchant ever needs to paste into Stripe: PayForceWebhookResourceGuest routes both
     *  one-time and recurring/subscription events off this same endpoint, by Stripe event type. */
    private static final String WEBHOOK_PATH = '/services/apexrest/GatewayForce/gatewayforce/webhook/stripe/';

    /**
     * Where PayForceWebhookRouterGuest listens for Authorize.Net. The gateway is in the path and the
     * merchant is not: the verifier finds the merchant from the transaction itself (see
     * PayForceAuthorizeNetWebhookVerifier). The last segment must equal the Gateway_Key__c of the
     * Webhook_Gateway__mdt row, or the router answers 404 "unknown gateway".
     */
    private static final String AUTHORIZE_NET_WEBHOOK_PATH =
        '/services/apexrest/GatewayForce/gatewayforce/webhook/v2/authorizenet';

    /** As above, for PayPal - Webhook_Gateway__mdt.Gateway_Key__c 'paypal' is the last segment. */
    private static final String PAYPAL_WEBHOOK_PATH =
        '/services/apexrest/GatewayForce/gatewayforce/webhook/v2/paypal';

    /** As above, for Braintree - Webhook_Gateway__mdt.Gateway_Key__c 'braintree' is the last segment. */
    private static final String BRAINTREE_WEBHOOK_PATH =
        '/services/apexrest/GatewayForce/gatewayforce/webhook/v2/braintree';

    /** As above, for Razorpay - Webhook_Gateway__mdt.Gateway_Key__c 'razorpay' is the last segment. */
    private static final String RAZORPAY_WEBHOOK_PATH =
        '/services/apexrest/GatewayForce/gatewayforce/webhook/v2/razorpay';

    /**
     * The URL an admin pastes into the gateway's own Webhooks settings, built from this merchant's
     * saved Site URL (Site Setup tab, just above Gateway Setup in the wizard) plus the path THAT
     * gateway's endpoint listens on. The path differs per gateway - pasting one gateway's URL into
     * another's dashboard sends its events to a verifier that cannot read them, which answers 401 and
     * the webhook never processes.
     *
     * @param gatewayName the gateway whose keys the admin is looking at (the Config Hub's selected
     *        gateway). Blank falls back to the merchant's active gateway.
     *
     * Null when there is no active site configuration yet, or none has a URL saved - the page
     * asks for that first rather than showing a link that cannot work - and null for a gateway that
     * has no webhook endpoint at all (Adyen, Square and the rest), rather than a URL that leads nowhere.
     */
    @AuraEnabled(cacheable=true)
    public static String getWebhookUrl(Id merchantId, String gatewayName) {
        if (merchantId == null) {
            return null;
        }
        String gateway = String.isBlank(gatewayName) ? activeGatewayName(merchantId) : gatewayName.trim();
        String path = webhookPathFor(gateway, merchantId);
        if (path == null) {
            return null;
        }
        List<Site_Configuration__c> sites = [
            SELECT Site_URL__c
            FROM Site_Configuration__c
            WHERE Merchant__c = :merchantId AND Site_URL__c != null
            ORDER BY Is_Active__c DESC, Site_Name__c NULLS LAST, Name
            LIMIT 1
        ];
        if (sites.isEmpty() || String.isBlank(sites[0].Site_URL__c)) {
            return null;
        }
        String base = sites[0].Site_URL__c.trim().replaceAll('/+$', '');
        if (!Pattern.matches('(?i)^https?://.*', base)) {
            base = 'https://' + base;
        }
        return base + path;
    }

    /**
     * The path a gateway's webhook endpoint answers on, or null when it has none.
     *
     * STRIPE STAYS ON ITS ORIGINAL ENDPOINT, NOT /webhook/v2/stripe. Both exist, but only the original
     * (PayForceWebhookResourceGuest) can process a Stripe delivery from the public site: it publishes a
     * platform event that an Automated Process subscriber turns into the Payment__c update, and it
     * carries the subscription events too. The v2 route writes inline, as the site Guest User, which
     * cannot Edit Payment__c, and it has no recurring routes - so pointing Stripe at it would accept
     * deliveries and quietly change nothing.
     */
    @TestVisible
    private static String webhookPathFor(String gatewayName, Id merchantId) {
        if (PayForceStripeAdapter.GATEWAY_NAME.equalsIgnoreCase(gatewayName)) {
            return WEBHOOK_PATH + merchantId;
        }
        if (PayForceGatewayService.AUTHORIZE_NET_GATEWAY_NAME.equalsIgnoreCase(gatewayName)) {
            return AUTHORIZE_NET_WEBHOOK_PATH;
        }
        if (PayForcePayPalAdapter.GATEWAY_NAME.equalsIgnoreCase(gatewayName)) {
            return PAYPAL_WEBHOOK_PATH;
        }
        if (PayForceBraintreeAdapter.GATEWAY_NAME.equalsIgnoreCase(gatewayName)) {
            return BRAINTREE_WEBHOOK_PATH;
        }
        if (PayForceRazorpayAdapter.GATEWAY_NAME.equalsIgnoreCase(gatewayName)) {
            return RAZORPAY_WEBHOOK_PATH;
        }
        return null;
    }

    /** The gateway the merchant is transacting on right now, or null when none is active. */
    private static String activeGatewayName(Id merchantId) {
        List<Gateway_Connection__c> active = [
            SELECT Gateway_Name__c
            FROM Gateway_Connection__c
            WHERE Merchant__c = :merchantId AND Is_Active__c = TRUE
            ORDER BY Is_Default__c DESC, Routing_Priority__c ASC NULLS LAST, LastModifiedDate DESC
            LIMIT 1
        ];
        return active.isEmpty() ? null : active[0].Gateway_Name__c;
    }

    @AuraEnabled
    public static Id saveGateway(Gateway_Connection__c record) {
        if (record == null) {
            throw new AuraHandledException('There is nothing to save.');
        }
        try {
            upsert record;
            PayForceAuditLogger.log(
                'Gateway Config Change', record.Id, 'Gateway_Connection__c',
                'Gateway connection saved: ' + record.Gateway_Name__c + ' (' + record.Environment__c + ')'
            );
            return record.Id;
        } catch (DmlException e) {
            // The single-active-gateway guardrail speaks through addError. Pass its wording straight
            // through - it already reads as an instruction to the admin.
            throw new AuraHandledException(e.getDmlMessage(0));
        } catch (Exception e) {
            throw asUserError(e, 'The gateway connection could not be saved.');
        }
    }

    @AuraEnabled
    public static Id activateGateway(Id gatewayConnectionId) {
        try {
            Gateway_Connection__c g = new Gateway_Connection__c(Id = gatewayConnectionId, Is_Active__c = true);
            update g;
            PayForceAuditLogger.log(
                'Gateway Config Change', gatewayConnectionId, 'Gateway_Connection__c',
                'Gateway connection activated.'
            );
            return gatewayConnectionId;
        } catch (DmlException e) {
            throw new AuraHandledException(e.getDmlMessage(0));
        } catch (Exception e) {
            throw asUserError(e, 'The gateway connection could not be activated.');
        }
    }

    /**
     * Performs a real request through the Named Credential so Tested means tested, not assumed.
     * The response body is never returned - only the status code and a fixed message - because a
     * gateway error body can carry detail that has no business on an admin screen.
     */
    @AuraEnabled
    public static ConnectionTestResult testConnection(Id gatewayConnectionId) {
        ConnectionTestResult r = new ConnectionTestResult();
        List<Gateway_Connection__c> rows = [
            SELECT Id, Named_Credential_API_Name__c, Gateway_Name__c,
                   /* PayPal only - PayForcePayPalAdapter.ping reads these two directly off the row,
                      the same reason resolveActiveGateway selects them - see that field's own
                      description. Blank for every other gateway and never referenced for one. */
                   PayPal_Client_Id__c, PayPal_Client_Secret__c
            FROM Gateway_Connection__c
            WHERE Id = :gatewayConnectionId
            LIMIT 1
        ];
        if (rows.isEmpty()) {
            r.success = false;
            r.statusCode = 0;
            r.message = 'That gateway connection no longer exists.';
            return r;
        }

        String credential = rows[0].Named_Credential_API_Name__c;
        if (String.isBlank(credential) || !Pattern.matches('^[A-Za-z][A-Za-z0-9_]*$', credential)) {
            r.success = false;
            r.statusCode = 0;
            r.message = 'This connection isn\'t fully set up yet. Please finish its configuration and try again.';
            return r;
        }

        /*
         * Stripe and PayPal both get a real authenticated call instead of a reachability ping. GET
         * on the bare host answers 404 (or, for PayPal, a plain 401 that has nothing to do with
         * whether the Client ID/Secret are right) whatever key you hold, so the generic probe below
         * would either call a bogus key "Connected" or call a genuine one "rejected" - neither is
         * the thing the admin actually wants to know. Stripe's /v1/balance and PayPal's own OAuth2
         * token exchange (see PayForcePayPalAdapter.ping) both need a working credential and nothing
         * else, which is what a pass here actually means.
         */
        if (PayForceStripeAdapter.GATEWAY_NAME.equalsIgnoreCase(rows[0].Gateway_Name__c)) {
            PayForceGatewayService.AuthResult probe = PayForceGatewayService.pingConnection(rows[0]);
            r.success = probe.success == true;
            r.statusCode = r.success ? 200 : 0;
            if (r.success) {
                r.message = 'Connected successfully. Your Stripe account is verified and ready to accept payments.';
                update new Gateway_Connection__c(
                    Id = gatewayConnectionId,
                    Connection_Status__c = 'Tested',
                    Last_Test_Date__c = System.now()
                );
            } else if (String.isBlank(probe.errorMessage)) {
                r.message = 'Stripe couldn\'t verify your account. Please check your API key and try again.';
            } else {
                r.message = probe.errorMessage;
            }
            return r;
        }

        if (PayForcePayPalAdapter.GATEWAY_NAME.equalsIgnoreCase(rows[0].Gateway_Name__c)) {
            PayForceGatewayService.AuthResult probe = PayForceGatewayService.pingConnection(rows[0]);
            r.success = probe.success == true;
            r.statusCode = r.success ? 200 : 0;
            if (r.success) {
                r.message = 'Connected successfully. Your PayPal account is verified and ready to accept payments.';
                update new Gateway_Connection__c(
                    Id = gatewayConnectionId,
                    Connection_Status__c = 'Tested',
                    Last_Test_Date__c = System.now()
                );
            } else {
                r.message = String.isBlank(probe.errorMessage)
                    ? 'PayPal couldn\'t verify your account. Please check your Client ID and Secret and try again.'
                    : probe.errorMessage;
            }
            return r;
        }

        if (PayForceBraintreeAdapter.GATEWAY_NAME.equalsIgnoreCase(rows[0].Gateway_Name__c)) {
            PayForceGatewayService.AuthResult probe = PayForceGatewayService.pingConnection(rows[0]);
            r.success = probe.success == true;
            r.statusCode = r.success ? 200 : 0;
            if (r.success) {
                r.message = 'Connected successfully. Your Braintree account is verified and ready to accept payments.';
                update new Gateway_Connection__c(
                    Id = gatewayConnectionId,
                    Connection_Status__c = 'Tested',
                    Last_Test_Date__c = System.now()
                );
            } else {
                r.message = String.isBlank(probe.errorMessage)
                    ? 'Braintree couldn\'t verify your account. Please check your Public Key and Private Key and try again.'
                    : probe.errorMessage;
            }
            return r;
        }

        if (PayForceRazorpayAdapter.GATEWAY_NAME.equalsIgnoreCase(rows[0].Gateway_Name__c)) {
            PayForceGatewayService.AuthResult probe = PayForceGatewayService.pingConnection(rows[0]);
            r.success = probe.success == true;
            r.statusCode = r.success ? 200 : 0;
            if (r.success) {
                r.message = 'Connected successfully. Your Razorpay account is verified and ready to accept payments.';
                update new Gateway_Connection__c(
                    Id = gatewayConnectionId,
                    Connection_Status__c = 'Tested',
                    Last_Test_Date__c = System.now()
                );
            } else {
                r.message = String.isBlank(probe.errorMessage)
                    ? 'Razorpay couldn\'t verify your account. Please check your Key ID and Key Secret and try again.'
                    : probe.errorMessage;
            }
            return r;
        }

        if (PayForceGatewayService.AUTHORIZE_NET_GATEWAY_NAME.equalsIgnoreCase(rows[0].Gateway_Name__c)) {
            PayForceGatewayService.AuthResult probe = PayForceGatewayService.pingConnection(rows[0]);
            r.success = probe.success == true;
            r.statusCode = r.success ? 200 : 0;
            if (r.success) {
                r.message = 'Connected successfully. Your Authorize.Net account is verified and ready to accept payments.';
                update new Gateway_Connection__c(
                    Id = gatewayConnectionId,
                    Connection_Status__c = 'Tested',
                    Last_Test_Date__c = System.now()
                );
            } else {
                r.message = String.isBlank(probe.errorMessage)
                    ? 'Authorize.Net couldn\'t verify your account. Please check your API Login ID and Transaction Key and try again.'
                    : probe.errorMessage;
            }
            return r;
        }

        try {
            HttpRequest req = new HttpRequest();
            req.setEndpoint('callout:' + credential + '/');
            req.setMethod('GET');
            req.setTimeout(20000);
            HttpResponse res = new Http().send(req);

            r.statusCode = res.getStatusCode();
            // Any answer at all proves the credential resolves and the host is reachable. A 401 means
            // the endpoint is there and the key is wrong, which is a different problem from a broken
            // Named Credential, so it is reported as a failure with its own wording.
            r.success = res.getStatusCode() > 0 && res.getStatusCode() < 400;
            if (r.success) {
                r.message = 'Connected successfully. Your payment gateway is verified and ready to accept payments.';
                update new Gateway_Connection__c(
                    Id = gatewayConnectionId,
                    Connection_Status__c = 'Tested',
                    Last_Test_Date__c = System.now()
                );
            } else if (res.getStatusCode() == 401 || res.getStatusCode() == 403) {
                r.message = 'We reached your payment gateway, but it rejected your saved credentials. Please check them and try again.';
            } else {
                r.message = 'Your payment gateway returned an unexpected response. Please try again in a moment.';
            }
        } catch (Exception e) {
            r.success = false;
            r.statusCode = 0;
            r.message = 'We couldn\'t reach your payment gateway. Please check your connection setup and try again.';
            System.debug(
                LoggingLevel.WARN,
                'testConnection failed for Named Credential ' + credential + ': ' + e.getTypeName() + ' - ' + e.getMessage()
            );
        }
        return r;
    }

    // ------------------------------------------------------------------ site configuration

    @AuraEnabled(cacheable=true)
    public static List<SiteRow> getSiteConfigurations(Id merchantId) {
        List<SiteRow> rows = new List<SiteRow>();
        /*
         * Named rows sort first. The client binds its form to the first row it is given, and a
         * merchant can accumulate half-filled rows; binding to one of those would show an empty
         * form for a site that is in fact configured.
         */
        for (Site_Configuration__c c : [
            SELECT Id, Name, Merchant__c, Site_Name__c, Site_URL__c, Experience_Site_Name__c,
                   Is_Active__c, Guest_Access_Enabled__c, Community_Access_Enabled__c, Checkout_Layout__c
            FROM Site_Configuration__c
            WHERE Merchant__c = :merchantId
            ORDER BY Is_Active__c DESC, Site_Name__c NULLS LAST, Name
            LIMIT 200
        ]) {
            rows.add(new SiteRow(c));
        }
        return rows;
    }

    @AuraEnabled
    public static Id saveSiteConfiguration(Site_Configuration__c record) {
        if (record == null) {
            throw new AuraHandledException('There is nothing to save.');
        }
        try {
            upsert record;
            PayForceAuditLogger.log('Update', record.Id, 'Site_Configuration__c', 'Site configuration saved.');
            return record.Id;
        } catch (Exception e) {
            throw asUserError(e, 'The site configuration could not be saved.');
        }
    }

    // ------------------------------------------------------------------ payment methods

    /**
     * What each gateway can actually take.
     *
     * The list an admin sees is this catalogue, not whatever Payment_Method__c rows happen to
     * exist: offering Apple Pay for a processor that will refuse it produces a checkout button
     * that fails at the moment a customer presses it, which is the worst place to find out.
     *
     * Order matters - it is the order the methods appear at checkout.
     */
    private static final Map<String, List<String>> GATEWAY_METHODS = new Map<String, List<String>>{
        'Stripe' => new List<String>{ 'Credit Card', 'Debit Card', 'ACH', 'Apple Pay', 'UPI' },
        // No Apple Pay: this app's Apple Pay is Stripe's Payment Request Button and the Authorize.Net
        // checkout has no path for it, so the chip would be offered and then do nothing.
        'Authorize.Net' => new List<String>{ 'Credit Card', 'Debit Card', 'ACH' },
        'PayPal' => new List<String>{ 'PayPal Wallet', 'Pay in 4', 'Credit Card', 'Debit Card' },
        'Braintree' => new List<String>{ 'Credit Card', 'Debit Card', 'ACH' },
        'Adyen' => new List<String>{
            'Credit Card', 'Debit Card', 'Wallets', 'Regional Direct Debits', 'Local Bank Transfers'
        },
        'Square' => new List<String>{ 'Credit Card', 'Debit Card', 'Apple Pay', 'UPI', 'Square Pay', 'Gift Cards' },
        'Razorpay' => new List<String>{ 'Credit Card', 'Debit Card', 'UPI', 'Net Banking', 'Wallets', 'Pay Later' }
    };

    /**
     * Entries that used to be stored under a different name.
     *
     * Credit Card and Debit Card replaced the single combined Cards row, and UPI replaced Google
     * Pay's row on the gateways that renamed it, so a merchant who had either switched on should
     * find the new row switched on rather than a fresh one reading off. Old rows are read for
     * their state and left where they are; nothing is rewritten behind the admin.
     */
    private static final Map<String, List<String>> METHOD_ALIASES = new Map<String, List<String>>{
        'Credit Card' => new List<String>{ 'Cards' },
        'Debit Card' => new List<String>{ 'Cards' },
        'UPI' => new List<String>{ 'Google Pay' },
        'Wallets' => new List<String>{ 'Wallet' },
        'Local Bank Transfers' => new List<String>{ 'Bank Transfer' }
    };

    /** The stored row for a catalogue entry, under its own name or one it used to have. */
    private static Payment_Method__c storedFor(Map<String, Payment_Method__c> stored, String type) {
        if (stored.containsKey(type)) {
            return stored.get(type);
        }
        if (METHOD_ALIASES.containsKey(type)) {
            for (String old : METHOD_ALIASES.get(type)) {
                if (stored.containsKey(old)) {
                    return stored.get(old);
                }
            }
        }
        return null;
    }

    /** What the payer is told a method is, where the bare picklist value would be terse. */
    private static final Map<String, String> METHOD_BLURB = new Map<String, String>{
        'ACH' => 'Direct debit from a US bank account',
        'Apple Pay' => 'Apple Pay on supported devices',
        'PayPal' => 'A PayPal balance or linked account',
        'PayPal Wallet' => 'Pay from a PayPal balance',
        'Pay in 4' => 'PayPal instalments, four payments',
        'Venmo' => 'A Venmo balance or linked account',
        'Wallets' => 'Digital wallets available in the payer region',
        'Regional Direct Debits' => 'SEPA, BACS and other local direct debits',
        'Local Bank Transfers' => 'Bank transfer in the payer country',
        'Square Pay' => 'The Square wallet',
        'Gift Cards' => 'Square gift cards',
        'UPI' => 'Google Pay, PhonePe, Paytm, BHIM',
        'Net Banking' => 'Direct transfer from major banks',
        'Pay Later' => 'Pay later and cardless EMI',
        'Credit Card' => 'Visa, Mastercard, American Express',
        'Debit Card' => 'Bank-issued debit cards',
        'Wallet' => 'Digital wallets',
        'Bank Transfer' => 'Manual bank transfer'
    };

    @TestVisible
    private static List<String> methodsFor(String gatewayName) {
        List<String> types = GATEWAY_METHODS.get(gatewayName);
        /* An unrecognised gateway still gets cards, which every processor here takes. */
        return types == null ? new List<String>{ 'Credit Card', 'Debit Card' } : types;
    }

    /**
     * The chip row for a checkout: the methods the merchant has switched on, narrowed to what the ACTIVE
     * gateway can take.
     *
     * Payment_Method__c rows belong to the merchant, not to a gateway, so switching gateway leaves the old
     * one's rows behind - a merchant who moves from PayPal to Authorize.Net still has "PayPal Wallet" and
     * "Pay in 4" switched on, and the checkout offered them to payers who would pick one and find nothing
     * to pay with. The Config Hub never showed them because it is built from the catalogue above; this puts
     * the checkout on the same catalogue, so the two cannot disagree. Order is the merchant's own.
     *
     * A row stored under an old name (METHOD_ALIASES) counts as the current entries it became, so a merchant
     * who still has the original combined "Cards" row switched on keeps both card chips.
     */
    public static List<String> narrowToGateway(String gatewayName, List<String> enabled) {
        List<String> kept = new List<String>();
        if (enabled == null) {
            return kept;
        }
        List<String> catalogue = methodsFor(gatewayName);
        Set<String> known = new Set<String>(catalogue);
        for (String method : enabled) {
            if (known.contains(method)) {
                if (!kept.contains(method)) {
                    kept.add(method);
                }
                continue;
            }
            for (String entry : catalogue) {
                List<String> oldNames = METHOD_ALIASES.get(entry);
                if (oldNames != null && oldNames.contains(method) && !kept.contains(entry)) {
                    kept.add(entry);
                }
            }
        }
        return kept;
    }

    /**
     * The methods this merchant's gateway supports, each carrying whether it is switched on.
     *
     * Built from the catalogue rather than from the stored rows, so the list cannot show the same
     * method twice however many rows accumulated, and cannot offer one the gateway would reject.
     * A stored row only supplies the on/off state and the id to write back to.
     */
    @AuraEnabled(cacheable=true)
    public static List<MethodRow> getPaymentMethods(Id merchantId) {
        List<Gateway_Connection__c> active = [
            SELECT Gateway_Name__c
            FROM Gateway_Connection__c
            WHERE Merchant__c = :merchantId AND Is_Active__c = TRUE
            ORDER BY LastModifiedDate DESC
            LIMIT 1
        ];
        String gateway = active.isEmpty() ? null : active[0].Gateway_Name__c;

        /* First row wins per type, so duplicates left by earlier builds stop being separate rows. */
        Map<String, Payment_Method__c> stored = new Map<String, Payment_Method__c>();
        for (Payment_Method__c m : [
            SELECT Id, Name, Merchant__c, Method_Type__c, Is_Enabled__c, Display_Order__c,
                   Display_Label__c, Description__c, Icon_Name__c, Min_Amount__c, Max_Amount__c,
                   Gateway_Connection__c, Gateway_Connection__r.Name
            FROM Payment_Method__c
            WHERE Merchant__c = :merchantId
            ORDER BY Is_Enabled__c DESC, CreatedDate
            LIMIT 500
        ]) {
            if (!stored.containsKey(m.Method_Type__c)) {
                stored.put(m.Method_Type__c, m);
            }
        }

        List<MethodRow> rows = new List<MethodRow>();
        Integer order = 0;
        for (String type : methodsFor(gateway)) {
            Payment_Method__c m = storedFor(stored, type);
            MethodRow r = (m == null) ? new MethodRow(type) : new MethodRow(m);
            r.methodType = type;
            r.displayLabel = METHOD_BLURB.containsKey(type) ? METHOD_BLURB.get(type) : type;
            r.displayOrder = order++;
            r.gatewayName = gateway;
            rows.add(r);
        }
        return rows;
    }

    /**
     * Switches one method on or off for a merchant.
     *
     * Keyed on the method type rather than a record id because the list is generated from the
     * gateway catalogue: a type the merchant has never used has no row to point at yet, and
     * toggling it has to create one.
     */
    @AuraEnabled
    public static Id setMethodEnabled(Id merchantId, String methodType, Boolean enabled) {
        if (merchantId == null || String.isBlank(methodType)) {
            throw new AuraHandledException('Choose a merchant and a payment method.');
        }
        try {
            List<Payment_Method__c> existing = [
                SELECT Id
                FROM Payment_Method__c
                WHERE Merchant__c = :merchantId AND Method_Type__c = :methodType
                ORDER BY CreatedDate
                LIMIT 1
            ];
            Payment_Method__c m = existing.isEmpty()
                ? new Payment_Method__c(
                      Name = methodType.left(80),
                      Merchant__c = merchantId,
                      Method_Type__c = methodType,
                      Display_Label__c = methodType
                  )
                : existing[0];
            m.Is_Enabled__c = (enabled == true);
            upsert m;

            PayForceAuditLogger.log(
                'Update', m.Id, 'Payment_Method__c',
                methodType + ((enabled == true) ? ' enabled.' : ' disabled.')
            );
            return m.Id;
        } catch (Exception e) {
            throw asUserError(e, 'The payment method could not be changed.');
        }
    }

    @AuraEnabled
    public static Id savePaymentMethod(Payment_Method__c record) {
        if (record == null) {
            throw new AuraHandledException('There is nothing to save.');
        }
        try {
            upsert record;
            PayForceAuditLogger.log('Update', record.Id, 'Payment_Method__c', 'Payment method saved: ' + record.Method_Type__c);
            return record.Id;
        } catch (Exception e) {
            throw asUserError(e, 'The payment method could not be saved.');
        }
    }

    @AuraEnabled
    public static Id togglePaymentMethod(Id recordId, Boolean enabled) {
        try {
            update new Payment_Method__c(Id = recordId, Is_Enabled__c = (enabled == true));
            PayForceAuditLogger.log(
                'Update', recordId, 'Payment_Method__c',
                'Payment method ' + (enabled == true ? 'enabled' : 'disabled') + '.'
            );
            return recordId;
        } catch (Exception e) {
            throw asUserError(e, 'The payment method could not be updated.');
        }
    }

    @AuraEnabled
    public static void deletePaymentMethod(Id recordId) {
        try {
            delete new Payment_Method__c(Id = recordId);
            PayForceAuditLogger.log('Delete', recordId, 'Payment_Method__c', 'Payment method removed.');
        } catch (Exception e) {
            throw asUserError(e, 'The payment method could not be removed.');
        }
    }

    // ------------------------------------------------------------------ payment component

    @AuraEnabled(cacheable=true)
    public static List<MappingRow> getObjectMappings() {
        List<MappingRow> rows = new List<MappingRow>();
        for (Payment_Object_Mapping__c m : [
            SELECT Id, Name, Object_API_Name__c, Amount_Field_API_Name__c,
                   Reference_Field_API_Name__c, Is_Enabled__c
            FROM Payment_Object_Mapping__c
            WHERE Is_Enabled__c = TRUE
            ORDER BY Name
        ]) {
            rows.add(new MappingRow(m));
        }
        return rows;
    }

    /**
     * The objects a payment component may be dropped onto: anything custom, plus the standard records
     * a payment realistically hangs off. Filtered to createable and queryable so the list cannot offer
     * something the running user could never use.
     */
    @AuraEnabled(cacheable=true)
    public static List<ObjectOption> getAvailableObjects() {
        Set<String> standardAllowList = new Set<String>{
            'opportunity', 'order', 'case', 'account', 'contract', 'invoice'
        };
        // Keyed on label so the list can be sorted without ObjectOption implementing Comparable;
        // the API name is appended to keep two objects sharing a label from colliding.
        Map<String, ObjectOption> bySortKey = new Map<String, ObjectOption>();
        for (Schema.SObjectType t : Schema.getGlobalDescribe().values()) {
            Schema.DescribeSObjectResult d = t.getDescribe();
            if (!d.isCreateable() || !d.isQueryable() || d.isDeprecatedAndHidden()) {
                continue;
            }
            String api = d.getName();
            Boolean isCustom = d.isCustom();
            if (isCustom || standardAllowList.contains(api.toLowerCase())) {
                bySortKey.put(d.getLabel() + '|' + api, new ObjectOption(api, d.getLabel(), isCustom));
            }
            if (bySortKey.size() >= 300) {
                break;
            }
        }
        List<String> sortKeys = new List<String>(bySortKey.keySet());
        sortKeys.sort();

        List<ObjectOption> options = new List<ObjectOption>();
        for (String key : sortKeys) {
            options.add(bySortKey.get(key));
        }
        return options;
    }


    // ------------------------------------------------------------------ guided setup writes
    //
    // These take primitives rather than an SObject. In a namespaced org an SObject parameter
    // serialises from LWC with GatewayForce__ prefixed keys, and a plain object literal from the
    // client silently loses every custom field. Primitives cannot drift that way.

    /**
     * Creates or updates one gateway connection from the Payment Gateway step.
     *
     * NO SECRET IS ACCEPTED HERE, BY DESIGN. An apiKey argument on this method would land a live
     * processor credential in a queryable field, in the debug log and in every report on the
     * object. The admin does type those keys in the same step, but they travel through
     * PayForceCredentialService into the platform's encrypted credential store; all this record
     * ever holds is the developer name of the Named Credential they went into.
     */
    @AuraEnabled
    public static Id saveGatewayConnection(
        Id recordId,
        Id merchantId,
        String name,
        String gatewayName,
        String environment,
        String merchantAccountId,
        String publishableKey,
        String namedCredential
    ) {
        try {
            Gateway_Connection__c g = (recordId == null)
                ? new Gateway_Connection__c(Merchant__c = merchantId)
                : new Gateway_Connection__c(Id = recordId);

            g.Name = String.isBlank(name) ? gatewayName + ' ' + environment : name;
            g.Gateway_Name__c = gatewayName;
            g.Environment__c = String.isBlank(environment) ? 'Sandbox' : environment;
            g.Merchant_Account_ID__c = merchantAccountId;
            /*
             * The PUBLIC half of the key pair, stored in the clear on purpose: it has to reach the
             * payer's browser for Stripe to mount the card fields inside our own checkout. The
             * secret key is not here and never is - it lives in the Named Credential.
             */
            g.Publishable_Key__c = publishableKey;
            g.Named_Credential_API_Name__c = namedCredential;
            if (recordId == null) {
                g.Connection_Status__c = 'Draft';
            }

            upsert g;
            PayForceAuditLogger.log(
                'Gateway Config Change', g.Id, 'Gateway_Connection__c',
                'Gateway connection saved from the setup wizard: ' + gatewayName + ' (' + g.Environment__c + ')'
            );
            return g.Id;
        } catch (DmlException e) {
            throw new AuraHandledException(e.getDmlMessage(0));
        } catch (Exception e) {
            throw asUserError(e, 'The gateway connection could not be saved.');
        }
    }

    /**
     * Saves the two merchant facts the site step shows: the business name and the currency
     * everything is priced in.
     *
     * Separate from saveSiteConfiguration2 because these live on Merchant__c, not on the site
     * record - the site step just happens to be where an admin sees them.
     */
    @AuraEnabled
    public static Id saveMerchantProfile(Id merchantId, String businessName, String currencyCode) {
        if (merchantId == null) {
            throw new AuraHandledException('Choose a merchant first.');
        }
        if (String.isBlank(businessName)) {
            throw new AuraHandledException('The business profile needs a name.');
        }
        try {
            Merchant__c m = new Merchant__c(Id = merchantId, Name = businessName.trim().left(80));
            if (String.isNotBlank(currencyCode)) {
                m.Default_Currency__c = currencyCode;
            }
            update m;
            PayForceAuditLogger.log('Update', merchantId, 'Merchant__c', 'Business profile saved.');
            return merchantId;
        } catch (Exception e) {
            throw asUserError(e, 'The business profile could not be saved.');
        }
    }

    /** The currencies a merchant can be priced in, read from the field rather than hard-coded. */
    @AuraEnabled(cacheable=true)
    public static List<String> getCurrencyOptions() {
        List<String> out = new List<String>();
        for (Schema.PicklistEntry e : Merchant__c.Default_Currency__c.getDescribe().getPicklistValues()) {
            if (e.isActive()) {
                out.add(e.getValue());
            }
        }
        return out;
    }

    /** Creates or updates the Experience site configuration from the Site Configuration step. */
    @AuraEnabled
    public static Id saveSiteConfiguration2(
        Id recordId,
        Id merchantId,
        String siteName,
        String siteUrl,
        String experienceSiteName,
        Boolean isActive
    ) {
        try {
            Site_Configuration__c c = (recordId == null)
                ? new Site_Configuration__c(Merchant__c = merchantId, Name = 'Portal Configuration')
                : new Site_Configuration__c(Id = recordId);

            c.Site_Name__c = siteName;
            c.Site_URL__c = siteUrl;
            c.Experience_Site_Name__c = experienceSiteName;
            c.Is_Active__c = (isActive == true);
            upsert c;

            PayForceAuditLogger.log('Update', c.Id, 'Site_Configuration__c', 'Site configuration saved from the setup wizard.');
            return c.Id;
        } catch (Exception e) {
            throw asUserError(e, 'The site configuration could not be saved.');
        }
    }

    /** Adds one payment method from the Add Payment Method dialog. */
    @AuraEnabled
    public static Id addPaymentMethod(
        Id merchantId,
        String displayLabel,
        String methodType,
        String description,
        Boolean enabled
    ) {
        if (merchantId == null) {
            throw new AuraHandledException('Choose a merchant before adding a payment method.');
        }
        if (String.isBlank(methodType)) {
            throw new AuraHandledException('Choose a payment method type.');
        }
        try {
            Integer existing = [SELECT COUNT() FROM Payment_Method__c WHERE Merchant__c = :merchantId];
            Payment_Method__c m = new Payment_Method__c(
                Name = String.isBlank(displayLabel) ? methodType : displayLabel.left(80),
                Merchant__c = merchantId,
                Method_Type__c = methodType,
                Display_Label__c = String.isBlank(displayLabel) ? methodType : displayLabel,
                Description__c = description,
                Is_Enabled__c = (enabled == true),
                Display_Order__c = existing + 1
            );
            insert m;
            PayForceAuditLogger.log('Create', m.Id, 'Payment_Method__c', 'Payment method added: ' + methodType);
            return m.Id;
        } catch (DmlException e) {
            throw new AuraHandledException(e.getDmlMessage(0));
        } catch (Exception e) {
            throw asUserError(e, 'The payment method could not be added.');
        }
    }

    // ------------------------------------------------------------------ helpers


    private static Merchant__c resolveMerchant(Id merchantId) {
        List<Merchant__c> rows = (merchantId == null)
            ? [SELECT Id, Name, Subscription_Status__c FROM Merchant__c ORDER BY CreatedDate LIMIT 1]
            : [SELECT Id, Name, Subscription_Status__c FROM Merchant__c WHERE Id = :merchantId LIMIT 1];
        return rows.isEmpty() ? null : rows[0];
    }

    private static AuraHandledException asUserError(Exception e, String userMessage) {
        System.debug(LoggingLevel.ERROR, 'PayForceConfigController: ' + e.getTypeName() + ' - ' + e.getMessage());
        AuraHandledException ex = new AuraHandledException(userMessage);
        ex.setMessage(userMessage);
        return ex;
    }
}