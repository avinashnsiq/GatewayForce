/**
 * Cover for the portal design controller.
 *
 * Written after savePortalDesign was found to fail for every admin who pressed Save: it took a
 * PortalDesign parameter, Aura could not bind one, and the request died inside the framework
 * before the method body ran. Nothing caught it because this class had no test at all, and the
 * one path a test would have exercised is the round trip - read the design, hand it straight
 * back, expect it to persist. That is what saveRoundTripPersists does.
 */
@IsTest
private class PayForcePortalDesignControllerTest {
    private static Merchant__c merchant() {
        Merchant__c m = PayForceTestDataFactory.merchant();
        /* siteConfig inserts what it returns, so the design has a record to load. */
        PayForceTestDataFactory.siteConfig(m);
        return m;
    }

    /* The shape the browser sends: whatever it was given, minus the derived tokens. */
    private static String payloadFrom(PayForcePortalDesignController.PortalDesign d, Id merchantId) {
        Map<String, Object> body = (Map<String, Object>) JSON.deserializeUntyped(JSON.serialize(d));
        body.remove('themeTokens');
        body.put('merchantId', String.valueOf(merchantId));
        return JSON.serialize(body);
    }

    @IsTest
    static void readsTheConfiguredDesign() {
        Merchant__c m = merchant();

        Test.startTest();
        PayForcePortalDesignController.PortalDesign d = PayForcePortalDesignController.getPortalDesign(m.Id);
        Test.stopTest();

        Assert.isNotNull(d, 'A merchant with a site configuration has a design.');
        Assert.areEqual('#355872', d.primaryColor, 'The stored primary colour comes back.');
        Assert.isNotNull(d.themeTokens, 'The derived tokens are built on the way out.');
        Assert.areEqual('#355872', d.themeTokens.get('card'), 'card token follows the primary colour.');
    }

    /**
     * The exact path the Config Hub takes when an admin presses Save without editing anything.
     * This is the one that was broken in production.
     */
    @IsTest
    static void saveRoundTripPersists() {
        Merchant__c m = merchant();
        PayForcePortalDesignController.PortalDesign d = PayForcePortalDesignController.getPortalDesign(m.Id);
        d.primaryColor = '#123456';

        Test.startTest();
        PayForcePortalDesignController.PortalDesign saved =
            PayForcePortalDesignController.savePortalDesign(payloadFrom(d, m.Id));
        Test.stopTest();

        Assert.areEqual('#123456', saved.primaryColor, 'The saved design is returned.');
        Site_Configuration__c cfg = [
            SELECT Primary_Color__c FROM Site_Configuration__c WHERE Id = :saved.recordId
        ];
        Assert.areEqual('#123456', cfg.Primary_Color__c, 'The colour reached the record.');
    }

    /** Saving twice must update the row it read, not leave a trail of half-filled ones behind. */
    @IsTest
    static void saveUpdatesRatherThanInserting() {
        Merchant__c m = merchant();
        Integer before = [SELECT COUNT() FROM Site_Configuration__c WHERE Merchant__c = :m.Id];
        PayForcePortalDesignController.PortalDesign d = PayForcePortalDesignController.getPortalDesign(m.Id);

        Test.startTest();
        PayForcePortalDesignController.savePortalDesign(payloadFrom(d, m.Id));
        PayForcePortalDesignController.savePortalDesign(payloadFrom(d, m.Id));
        Test.stopTest();

        Assert.areEqual(
            before,
            [SELECT COUNT() FROM Site_Configuration__c WHERE Merchant__c = :m.Id],
            'Two saves must not add rows.'
        );
    }

    @IsTest
    static void rejectsAColourThatIsNotAColour() {
        Merchant__c m = merchant();
        PayForcePortalDesignController.PortalDesign d = PayForcePortalDesignController.getPortalDesign(m.Id);
        d.primaryColor = 'url(javascript:alert(1))';

        Test.startTest();
        String message;
        try {
            PayForcePortalDesignController.savePortalDesign(payloadFrom(d, m.Id));
        } catch (Exception e) {
            message = e.getMessage();
        }
        Test.stopTest();

        Assert.isNotNull(message, 'A colour that is not a hex value is refused.');
    }

    @IsTest
    static void refusesEmptyAndUnreadablePayloads() {
        Test.startTest();
        String blankMessage;
        try {
            PayForcePortalDesignController.savePortalDesign('   ');
        } catch (AuraHandledException e) {
            blankMessage = 'refused';
        }

        String brokenMessage;
        try {
            PayForcePortalDesignController.savePortalDesign('{ not json at all');
        } catch (AuraHandledException e) {
            brokenMessage = 'refused';
        }
        Test.stopTest();

        Assert.areEqual('refused', blankMessage, 'Nothing to save is refused by name.');
        Assert.areEqual('refused', brokenMessage, 'Unreadable JSON is refused, not swallowed.');
    }

    @IsTest
    static void resetRestoresTheShippedDefault() {
        Merchant__c m = merchant();

        Test.startTest();
        PayForcePortalDesignController.PortalDesign restored = PayForcePortalDesignController.resetPortalDesign(m.Id);
        Test.stopTest();

        Assert.isNotNull(restored, 'Reset returns the design it restored.');
        Assert.isNotNull(restored.primaryColor, 'The restored design carries a primary colour.');
    }

    @IsTest
    static void presetsAreOffered() {
        Test.startTest();
        List<PayForcePortalDesignController.ThemePreset> presets = PayForcePortalDesignController.getThemePresets();
        Test.stopTest();

        Assert.isFalse(presets.isEmpty(), 'The hub needs presets to show.');
    }
}