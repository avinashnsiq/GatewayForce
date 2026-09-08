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
 * has genuinely succeeded. It is exercised by hand against the org instead.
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
        Assert.isFalse(s.isConfigured, 'Nothing readable means nothing configured.');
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
            PayForceCredentialService.saveCredentials(null, UNMANAGED_GATEWAY, 'Sandbox', 'k', null, null);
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
            PayForceCredentialService.saveCredentials(null, MANAGED_GATEWAY, 'Sandbox', null, '   ', '');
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
            PayForceCredentialService.saveCredentials(null, MANAGED_GATEWAY, 'Sandbox', 'sk_test_value', null, null);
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
                PayForceCredentialService.saveCredentials(null, MANAGED_GATEWAY, 'Sandbox', 'sk_test_value', null, null);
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