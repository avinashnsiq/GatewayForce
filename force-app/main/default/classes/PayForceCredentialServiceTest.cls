/**
 * Tests for PayForceCredentialService.
 *
 * ConnectApi.NamedCredentials has no test mock, so every call into the real credential store
 * throws inside a test context. That is not a gap to work around, it is the shape of the
 * class: each entry point is written so a failure there surfaces as a clean AuraHandledException
 * and never as a raw platform error in the admin's face. These tests pin that behaviour, along
 * with all of the reasoning that happens before the platform is ever asked.
 *
 * The one path they cannot reach is stampConnection, which only runs after a credential write
 * has genuinely succeeded. It is exercised by hand against the org instead - along with
 * writeBodyAuthFields, which runs immediately after stampConnection for the same reason.
 */
@IsTest
private class PayForceCredentialServiceTest {

    private static final String MANAGED_GATEWAY = 'Stripe';
    private static final String UNMANAGED_GATEWAY = 'Other';

    // ------------------------------------------------------------------ status

    @IsTest
    static void statusForUnmanagedGatewayReportsNothingToConfigure() {
        Test.startTest();
        PayForceCredentialService.CredentialStatus s =
            PayForceCredentialService.getCredentialStatus(UNMANAGED_GATEWAY, 'Sandbox');
        Test.stopTest();

        Assert.isFalse(s.managed, 'A gateway with no shipped credential pair is not managed.');
        Assert.isNull(s.namedCredential, 'An unmanaged gateway must not claim a Named Credential.');
        Assert.isNull(s.endpoint, 'An unmanaged gateway has no known endpoint.');
        Assert.isFalse(s.isConfigured, 'Nothing can be configured for an unmanaged gateway.');
    }

    @IsTest
    static void statusForManagedGatewayNamesTheCredentialPair() {
        Test.startTest();
        PayForceCredentialService.CredentialStatus s =
            PayForceCredentialService.getCredentialStatus(MANAGED_GATEWAY, 'Sandbox');
        Test.stopTest();

        Assert.isTrue(s.managed, 'Stripe ships with a credential pair.');
        Assert.isTrue(
            s.namedCredential.endsWith('GatewayForce_Stripe_Sandbox'),
            'Expected the Stripe sandbox Named Credential, got ' + s.namedCredential
        );
        Assert.areEqual(
            s.namedCredential + '_EC', s.externalCredential,
            'The External Credential is the Named Credential name plus _EC.'
        );
        Assert.areEqual('https://api.stripe.com', s.endpoint, 'The admin should see where the key will be sent.');
    }

    @IsTest
    static void statusNeverReportsASecretItCannotSee() {
        Test.startTest();
        PayForceCredentialService.CredentialStatus s =
            PayForceCredentialService.getCredentialStatus(MANAGED_GATEWAY, 'Live');
        Test.stopTest();

        // The credential store is unreachable from a test context, so the honest answer is
        // "nothing stored" rather than an error the admin cannot act on.
        Assert.isFalse(s.hasApiKey, 'An unreadable store must not be reported as holding a key.');
        Assert.isFalse(s.hasSecretKey, 'An unreadable store must not be reported as holding a secret.');
        Assert.isFalse(s.hasWebhookSecret, 'An unreadable store must not be reported as holding a webhook secret.');
        Assert.isFalse(s.hasSignatureKey, 'An unreadable store must not be reported as holding a signature key.');
        Assert.isFalse(s.isConfigured, 'Nothing readable means nothing configured.');
    }

    @IsTest
    static void statusDeclaresDifferentFieldsPerGatewayNotByBranching() {
        Test.startTest();
        PayForceCredentialService.CredentialStatus stripe =
            PayForceCredentialService.getCredentialStatus('Stripe', 'Sandbox');
        PayForceCredentialService.CredentialStatus authorizeNet =
            PayForceCredentialService.getCredentialStatus('Authorize.Net', 'Sandbox');
        PayForceCredentialService.CredentialStatus undeclared =
            PayForceCredentialService.getCredentialStatus('PayPal', 'Sandbox');
        Test.stopTest();

        Assert.areEqual(
            new List<String>{ 'apiKey', 'secretKey' }, stripe.visibleFields,
            'Stripe verifies webhooks by calling Stripe back, so it needs neither a webhook secret nor a signature key.'
        );
        Assert.areEqual(
            new List<String>{ 'apiKey', 'secretKey', 'signatureKey' }, authorizeNet.visibleFields,
            'Authorize.Net proves an inbound webhook with an HMAC-SHA512 signature key, not a webhook secret.'
        );
        Assert.areEqual(
            new List<String>{ 'apiKey', 'secretKey', 'webhookSecret' }, undeclared.visibleFields,
            'A gateway with no entry in the field map falls back to today\'s three-field shape.'
        );
    }

    @IsTest
    static void statusHandlesEveryManagedGatewayAndEnvironment() {
        List<String> gateways = new List<String>{
            'Stripe', 'Authorize.Net', 'PayPal', 'Braintree', 'Adyen', 'Square', 'Razorpay'
        };

        Test.startTest();
        for (String g : gateways) {
            for (String env : new List<String>{ 'Sandbox', 'Live' }) {
                PayForceCredentialService.CredentialStatus s =
                    PayForceCredentialService.getCredentialStatus(g, env);
                Assert.isTrue(s.managed, g + ' / ' + env + ' should be managed.');
                Assert.isNotNull(s.endpoint, g + ' / ' + env + ' should name an endpoint.');
                Assert.isTrue(
                    s.namedCredential.endsWith('_' + env),
                    'The environment belongs in the credential name: ' + s.namedCredential
                );
            }
        }
        Test.stopTest();
    }

    @IsTest
    static void statusRejectsABlankEnvironment() {
        Test.startTest();
        PayForceCredentialService.CredentialStatus s =
            PayForceCredentialService.getCredentialStatus(MANAGED_GATEWAY, null);
        Test.stopTest();

        Assert.isFalse(s.managed, 'Without an environment there is no single credential to address.');
    }

    // ------------------------------------------------------------------ save

    @IsTest
    static void saveRejectsAnUnmanagedGateway() {
        Test.startTest();
        try {
            PayForceCredentialService.saveCredentials(null, UNMANAGED_GATEWAY, 'Sandbox', 'k', null, null, null);
            Assert.fail('Storing a key for a gateway with no credential pair should be refused.');
        } catch (AuraHandledException e) {
            // expected
        }
        Test.stopTest();
    }

    @IsTest
    static void saveRejectsAnEmptyForm() {
        Test.startTest();
        try {
            PayForceCredentialService.saveCredentials(null, MANAGED_GATEWAY, 'Sandbox', null, '   ', '', null);
            Assert.fail('A form with nothing but whitespace should be refused, not written.');
        } catch (AuraHandledException e) {
            // expected
        }
        Test.stopTest();
    }

    @IsTest
    static void saveSurfacesAStoreFailureAsAHandledError() {
        Test.startTest();
        try {
            PayForceCredentialService.saveCredentials(null, MANAGED_GATEWAY, 'Sandbox', 'sk_test_value', null, null, null);
            Assert.fail('The credential store is unreachable in a test context, so this must throw.');
        } catch (AuraHandledException e) {
            // The point is that the platform error was caught and re-thrown as something the
            // LWC can display, rather than escaping as a ConnectApiException.
        }
        Test.stopTest();
    }

    @IsTest
    static void saveRequiresAConfigurationAdmin() {
        User reader = buildRestrictedUser();

        Test.startTest();
        System.runAs(reader) {
            try {
                PayForceCredentialService.saveCredentials(null, MANAGED_GATEWAY, 'Sandbox', 'sk_test_value', null, null, null);
                Assert.fail('A user without Customize Application must not be able to store gateway keys.');
            } catch (AuraHandledException e) {
                // expected
            }
        }
        Test.stopTest();
    }

    // ------------------------------------------------------------------ clear

    @IsTest
    static void clearRejectsAnUnmanagedGateway() {
        Test.startTest();
        try {
            PayForceCredentialService.clearCredentials(UNMANAGED_GATEWAY, 'Sandbox');
            Assert.fail('There is nothing to clear for a gateway with no credential pair.');
        } catch (AuraHandledException e) {
            // expected
        }
        Test.stopTest();
    }

    @IsTest
    static void clearIsAQuietNoOpWhenNothingIsStored() {
        Test.startTest();
        PayForceCredentialService.CredentialStatus s =
            PayForceCredentialService.clearCredentials(MANAGED_GATEWAY, 'Sandbox');
        Test.stopTest();

        Assert.isFalse(s.isConfigured, 'Clearing an empty slot leaves it empty and raises nothing.');
    }

    @IsTest
    static void clearRequiresAConfigurationAdmin() {
        User reader = buildRestrictedUser();

        Test.startTest();
        System.runAs(reader) {
            try {
                PayForceCredentialService.clearCredentials(MANAGED_GATEWAY, 'Sandbox');
                Assert.fail('A user without Customize Application must not be able to remove gateway keys.');
            } catch (AuraHandledException e) {
                // expected
            }
        }
        Test.stopTest();
    }

    // ------------------------------------------------------------------ reveal

    @IsTest
    static void revealRequiresAConfigurationAdmin() {
        User reader = buildRestrictedUser();

        Test.startTest();
        System.runAs(reader) {
            try {
                PayForceCredentialService.revealStoredCredentials('Braintree', 'Sandbox');
                Assert.fail('A user without Customize Application must not be able to read gateway keys.');
            } catch (AuraHandledException e) {
                // expected
            }
        }
        Test.stopTest();
    }

    @IsTest
    static void revealReturnsOnlyWhatTheConnectionHoldsAndNothingForStripe() {
        Merchant__c m = new Merchant__c(Name = 'Reveal Merchant');
        insert m;
        insert new Gateway_Connection__c(
            Merchant__c = m.Id, Name = 'Braintree Sandbox', Gateway_Name__c = 'Braintree', Environment__c = 'Sandbox',
            Braintree_Private_Key__c = 'priv-value', Braintree_Merchant_Id__c = 'merch-value'
        );

        Test.startTest();
        Map<String, String> braintree = PayForceCredentialService.revealStoredCredentials('Braintree', 'Sandbox');
        Map<String, String> stripe = PayForceCredentialService.revealStoredCredentials('Stripe', 'Sandbox');
        Test.stopTest();

        Assert.areEqual('priv-value', braintree.get('secretKey'), 'The Private Key is the secretKey slot.');
        Assert.areEqual('merch-value', braintree.get('webhookSecret'), 'The Merchant ID is the webhookSecret slot.');
        Assert.isFalse(braintree.containsKey('apiKey'), 'Braintree has no apiKey slot; its Public Key is on the form.');
        Assert.isTrue(stripe.isEmpty(), 'Stripe keys live only in the encrypted store, which cannot return them.');
    }

    /** Razorpay asks for a Key Secret and a Webhook Secret; both are kept readable for Apex (the webhook HMAC needs the second). */
    @IsTest
    static void razorpayOffersAndHoldsBothAKeySecretAndAWebhookSecret() {
        Merchant__c m = new Merchant__c(Name = 'Razorpay Reveal Merchant');
        insert m;
        insert new Gateway_Connection__c(
            Merchant__c = m.Id, Name = 'Razorpay Sandbox', Gateway_Name__c = 'Razorpay', Environment__c = 'Sandbox',
            Razorpay_Key_Secret__c = 'key-secret-value', Razorpay_Webhook_Secret__c = 'webhook-secret-value'
        );

        Test.startTest();
        PayForceCredentialService.CredentialStatus status = PayForceCredentialService.getCredentialStatus('Razorpay', 'Sandbox');
        Map<String, String> revealed = PayForceCredentialService.revealStoredCredentials('Razorpay', 'Sandbox');
        Test.stopTest();

        Assert.isTrue(status.visibleFields.contains('secretKey'), 'The Key Secret is asked for.');
        Assert.isTrue(status.visibleFields.contains('webhookSecret'), 'The Webhook Secret is asked for.');
        Assert.isFalse(status.visibleFields.contains('apiKey'), 'The Key ID is the connection form\'s Publishable Key box.');
        Assert.isTrue(status.hasSecretKey, 'The stored Key Secret is reported as stored.');
        Assert.isTrue(status.hasWebhookSecret, 'The stored Webhook Secret is reported as stored.');
        Assert.areEqual('key-secret-value', revealed.get('secretKey'));
        Assert.areEqual('webhook-secret-value', revealed.get('webhookSecret'));
    }

    // ------------------------------------------------------------------ helper

    /** A user holding no administrative permission of any kind. */
    private static User buildRestrictedUser() {
        Profile p = [SELECT Id FROM Profile WHERE Name = 'Standard User' LIMIT 1];
        String suffix = String.valueOf(System.now().getTime());
        User u = new User(
            ProfileId = p.Id,
            LastName = 'Restricted',
            Email = 'pf.restricted.' + suffix + '@example.invalid',
            Username = 'pf.restricted.' + suffix + '@example.invalid',
            Alias = 'pfrst',
            TimeZoneSidKey = 'America/Los_Angeles',
            LocaleSidKey = 'en_US',
            EmailEncodingKey = 'UTF-8',
            LanguageLocaleKey = 'en_US'
        );
        insert u;
        return u;
    }
}