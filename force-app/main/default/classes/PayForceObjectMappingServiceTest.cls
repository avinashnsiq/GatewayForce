/**
 * Tests for PayForceObjectMappingService.
 *
 * A mapping decides which field a payment link reads its amount from, and that name is later
 * concatenated into a SOQL projection. The tests that matter are therefore the refusals: a field
 * that does not exist must never reach the database, because by the time it does the failure shows
 * up as a broken record page rather than as a bad save.
 */
@IsTest
private class PayForceObjectMappingServiceTest {

    // ------------------------------------------------------------------ options

    @IsTest
    static void objectOptionsOfferSomethingToMap() {
        Test.startTest();
        List<PayForceObjectMappingService.FieldOption> options =
            PayForceObjectMappingService.getObjectOptions();
        Test.stopTest();

        Assert.isFalse(options.isEmpty(), 'Every org has at least Account and Opportunity.');
        Set<String> apiNames = new Set<String>();
        for (PayForceObjectMappingService.FieldOption o : options) {
            apiNames.add(o.apiName);
        }
        Assert.isTrue(apiNames.contains('Opportunity'), 'Opportunity is the obvious thing to raise a payment from.');
        Assert.isTrue(apiNames.contains('Contact'), 'Contact was the object missing from the old curated list.');
        Assert.isTrue(apiNames.contains('User'), 'The list is deliberately unfiltered, not curated to a fixed set.');
    }

    @IsTest
    static void onlyNumericFieldsAreOfferedAsAnAmount() {
        Test.startTest();
        List<PayForceObjectMappingService.FieldOption> fields =
            PayForceObjectMappingService.getAmountFields('Opportunity');
        Test.stopTest();

        Set<String> apiNames = new Set<String>();
        for (PayForceObjectMappingService.FieldOption f : fields) {
            apiNames.add(f.apiName);
        }
        Assert.isTrue(apiNames.contains('Amount'), 'Amount is the field this whole feature exists for.');
        // Pointing the amount at a text field would produce a link that silently asks for zero.
        Assert.isFalse(apiNames.contains('Name'), 'A text field cannot hold an amount.');
        Assert.isFalse(apiNames.contains('StageName'), 'A picklist cannot hold an amount either.');
    }

    @IsTest
    static void referenceFieldsAreTheOnesAPayerCouldRecognise() {
        Test.startTest();
        List<PayForceObjectMappingService.FieldOption> fields =
            PayForceObjectMappingService.getReferenceFields('Opportunity');
        Test.stopTest();

        Set<String> apiNames = new Set<String>();
        for (PayForceObjectMappingService.FieldOption f : fields) {
            apiNames.add(f.apiName);
        }
        Assert.isTrue(apiNames.contains('Name'), 'The record name is the obvious reference.');
        Assert.isFalse(apiNames.contains('Amount'), 'A currency field is not a reference.');
    }

    /** The Email mapping picker only ever offers a real Email address to auto-fill Send To with. */
    @IsTest
    static void onlyEmailFieldsAreOfferedForTheEmailMapping() {
        Test.startTest();
        List<PayForceObjectMappingService.FieldOption> fields =
            PayForceObjectMappingService.getEmailFields('Contact');
        Test.stopTest();

        Set<String> apiNames = new Set<String>();
        for (PayForceObjectMappingService.FieldOption f : fields) {
            apiNames.add(f.apiName);
        }
        Assert.isTrue(apiNames.contains('Email'), 'Email is the field this mapping exists for.');
        Assert.isFalse(apiNames.contains('LastName'), 'A plain text field is not an email address.');
        Assert.isFalse(apiNames.contains('Phone'), 'A phone number is not an email address either.');
    }

    @IsTest
    static void anUnknownObjectYieldsNoFieldsRatherThanAnError() {
        Test.startTest();
        List<PayForceObjectMappingService.FieldOption> fields =
            PayForceObjectMappingService.getAmountFields('Not_A_Real_Object__c');
        List<PayForceObjectMappingService.FieldOption> blank =
            PayForceObjectMappingService.getAmountFields(null);
        Test.stopTest();

        Assert.isTrue(fields.isEmpty(), 'An object that does not exist has no fields to offer.');
        Assert.isTrue(blank.isEmpty(), 'Nothing chosen yet means nothing to offer.');
    }

    // ------------------------------------------------------------------ save

    @IsTest
    static void savingCreatesAMappingThatIsReadableImmediately() {
        Test.startTest();
        PayForceObjectMappingService.SaveResult r =
            PayForceObjectMappingService.saveMapping(null, 'Opportunity', 'Amount', 'Name', true);
        Test.stopTest();

        Assert.isNotNull(r.developerName, 'A synchronous save returns the row it wrote.');
        Payment_Object_Mapping__c row = [
            SELECT Object_API_Name__c, Amount_Field_API_Name__c, Reference_Field_API_Name__c, Is_Enabled__c
            FROM Payment_Object_Mapping__c WHERE Id = :r.developerName
        ];
        Assert.areEqual('Opportunity', row.Object_API_Name__c, 'The object is stored as chosen.');
        Assert.areEqual('Amount', row.Amount_Field_API_Name__c, 'The amount field is stored as chosen.');
        Assert.areEqual('Name', row.Reference_Field_API_Name__c, 'The reference field is stored as chosen.');
        Assert.isTrue(row.Is_Enabled__c, 'A mapping saved from the editor is live.');
    }

    @IsTest
    static void savingTheSameObjectTwiceUpdatesRatherThanDuplicates() {
        Test.startTest();
        PayForceObjectMappingService.saveMapping(null, 'Opportunity', 'Amount', null, true);
        PayForceObjectMappingService.saveMapping(null, 'Opportunity', 'ExpectedRevenue', 'Name', true);
        Test.stopTest();

        List<Payment_Object_Mapping__c> rows = [
            SELECT Amount_Field_API_Name__c FROM Payment_Object_Mapping__c WHERE Object_API_Name__c = 'Opportunity'
        ];
        // A second row would shadow the first, and which one won would depend on query order.
        Assert.areEqual(1, rows.size(), 'One mapping per object.');
        Assert.areEqual('ExpectedRevenue', rows[0].Amount_Field_API_Name__c, 'The later save wins.');
    }

    @IsTest
    static void aBlankReferenceFieldIsStoredAsNothing() {
        Test.startTest();
        PayForceObjectMappingService.SaveResult r =
            PayForceObjectMappingService.saveMapping(null, 'Account', 'AnnualRevenue', '   ', true);
        Test.stopTest();

        Payment_Object_Mapping__c row = [
            SELECT Reference_Field_API_Name__c FROM Payment_Object_Mapping__c WHERE Id = :r.developerName
        ];
        Assert.isNull(row.Reference_Field_API_Name__c, 'Whitespace is not a field name.');
    }

    // ------------------------------------------------------------------ refusals

    @IsTest
    static void anObjectThatDoesNotExistIsRefused() {
        Test.startTest();
        try {
            PayForceObjectMappingService.saveMapping(null, 'Not_A_Real_Object__c', 'Amount', null, true);
            Assert.fail('An object that does not describe must not be stored.');
        } catch (AuraHandledException e) {
            // expected
        }
        Test.stopTest();
    }

    @IsTest
    static void anAmountFieldThatDoesNotExistIsRefused() {
        Test.startTest();
        try {
            PayForceObjectMappingService.saveMapping(null, 'Opportunity', 'Not_A_Field__c', null, true);
            Assert.fail('The field name ends up in a SOQL projection, so it has to be real.');
        } catch (AuraHandledException e) {
            // expected
        }
        Test.stopTest();
    }

    @IsTest
    static void aReferenceFieldThatDoesNotExistIsRefused() {
        Test.startTest();
        try {
            PayForceObjectMappingService.saveMapping(null, 'Opportunity', 'Amount', 'Not_A_Field__c', true);
            Assert.fail('The reference field is validated the same way as the amount field.');
        } catch (AuraHandledException e) {
            // expected
        }
        Test.stopTest();
    }

    @IsTest
    static void anEmptyObjectOrAmountIsRefused() {
        Test.startTest();
        try {
            PayForceObjectMappingService.saveMapping(null, '', 'Amount', null, true);
            Assert.fail('Nothing to map.');
        } catch (AuraHandledException e) {
            // expected
        }
        try {
            PayForceObjectMappingService.saveMapping(null, 'Opportunity', '', null, true);
            Assert.fail('A mapping with no amount field would charge nothing.');
        } catch (AuraHandledException e) {
            // expected
        }
        Test.stopTest();
    }

    // ------------------------------------------------------------------ disable and delete

    @IsTest
    static void disablingLeavesTheMappingButStopsItCounting() {
        PayForceObjectMappingService.SaveResult saved =
            PayForceObjectMappingService.saveMapping(null, 'Opportunity', 'Amount', null, true);

        Test.startTest();
        PayForceObjectMappingService.disableMapping(saved.developerName);
        Test.stopTest();

        Payment_Object_Mapping__c row = [
            SELECT Is_Enabled__c FROM Payment_Object_Mapping__c WHERE Id = :saved.developerName
        ];
        Assert.isFalse(row.Is_Enabled__c, 'Disabled means switched off.');
        // Still listed, so the admin can switch it back on rather than wondering where it went.
        Assert.areEqual(1, [SELECT COUNT() FROM Payment_Object_Mapping__c], 'Disabling is not deleting.');
    }

    @IsTest
    static void deletingRemovesItOutright() {
        PayForceObjectMappingService.SaveResult saved =
            PayForceObjectMappingService.saveMapping(null, 'Account', 'AnnualRevenue', null, true);

        Test.startTest();
        PayForceObjectMappingService.deleteMapping(saved.developerName);
        Test.stopTest();

        Assert.areEqual(0, [SELECT COUNT() FROM Payment_Object_Mapping__c], 'Delete really deletes.');
    }

    @IsTest
    static void disablingSomethingThatIsGoneSaysSo() {
        Test.startTest();
        try {
            PayForceObjectMappingService.disableMapping(String.valueOf(UserInfo.getUserId()));
            Assert.fail('An id that names no mapping should be refused.');
        } catch (AuraHandledException e) {
            // expected
        }
        try {
            PayForceObjectMappingService.disableMapping('');
            Assert.fail('No id at all should be refused.');
        } catch (AuraHandledException e) {
            // expected
        }
        Test.stopTest();
    }

    // ------------------------------------------------------------------ list

    @IsTest
    static void theListShowsDisabledMappingsToo() {
        PayForceObjectMappingService.saveMapping(null, 'Opportunity', 'Amount', null, true);
        PayForceObjectMappingService.SaveResult off =
            PayForceObjectMappingService.saveMapping(null, 'Account', 'AnnualRevenue', null, true);
        PayForceObjectMappingService.disableMapping(off.developerName);

        Test.startTest();
        List<PayForceObjectMappingService.MappingRow> rows = PayForceObjectMappingService.getMappings();
        Test.stopTest();

        Assert.areEqual(2, rows.size(), 'A disabled mapping still has to be visible to be re-enabled.');
        Integer enabled = 0;
        for (PayForceObjectMappingService.MappingRow r : rows) {
            Assert.isNotNull(r.objectLabel, 'Every row carries a human-readable object label.');
            if (r.enabled) {
                enabled++;
            }
        }
        Assert.areEqual(1, enabled, 'Only one of the two is live.');
    }

    // ------------------------------------------------------------------ payment link expiration

    @IsTest
    static void theListCarriesFieldLabelsNotJustApiNames() {
        PayForceObjectMappingService.saveMapping(null, 'Opportunity', 'Amount', 'Name', true);

        Test.startTest();
        List<PayForceObjectMappingService.MappingRow> rows = PayForceObjectMappingService.getMappings();
        Test.stopTest();

        Assert.areEqual(Opportunity.Amount.getDescribe().getLabel(), rows[0].amountFieldLabel);
        Assert.areEqual(Opportunity.Name.getDescribe().getLabel(), rows[0].referenceFieldLabel);
    }

    @IsTest
    static void aSavedLinkWindowIsStoredAndReadBack() {
        Test.startTest();
        PayForceObjectMappingService.SaveResult r = PayForceObjectMappingService.saveMappingWithLinkValidity(
            null, 'Opportunity', 'Amount', null, true, 30
        );
        Test.stopTest();

        Payment_Object_Mapping__c row = [
            SELECT Link_Validity_Days__c FROM Payment_Object_Mapping__c WHERE Id = :r.developerName
        ];
        Assert.areEqual(30, row.Link_Validity_Days__c.intValue(), 'The chosen window is stored on the mapping.');

        List<PayForceObjectMappingService.MappingRow> rows = PayForceObjectMappingService.getMappings();
        Assert.areEqual(1, rows.size());
        Assert.areEqual(30, rows[0].linkValidDays, 'The Config Hub reads the same window back.');
    }

    @IsTest
    static void aNewMappingWithNoWindowGetsTheDefaultWeek() {
        Test.startTest();
        PayForceObjectMappingService.SaveResult r =
            PayForceObjectMappingService.saveMapping(null, 'Opportunity', 'Amount', null, true);
        Test.stopTest();

        Payment_Object_Mapping__c row = [
            SELECT Link_Validity_Days__c FROM Payment_Object_Mapping__c WHERE Id = :r.developerName
        ];
        Assert.areEqual(7, row.Link_Validity_Days__c.intValue(), 'A caller that names no window gets seven days.');
    }

    @IsTest
    static void everyObjectKeepsItsOwnWindow() {
        Test.startTest();
        PayForceObjectMappingService.saveMappingWithLinkValidity(null, 'Account', 'AnnualRevenue', null, true, 14);
        PayForceObjectMappingService.saveMappingWithLinkValidity(null, 'Opportunity', 'Amount', null, true, 90);
        Test.stopTest();

        Map<String, Integer> byObject = new Map<String, Integer>();
        for (PayForceObjectMappingService.MappingRow r : PayForceObjectMappingService.getMappings()) {
            byObject.put(r.objectApiName, r.linkValidDays);
        }
        Assert.areEqual(14, byObject.get('Account'), 'Account has its own window.');
        Assert.areEqual(90, byObject.get('Opportunity'), 'Opportunity has a different one.');
    }

    @IsTest
    static void resavingWithoutAWindowLeavesTheStoredOneAlone() {
        PayForceObjectMappingService.saveMappingWithLinkValidity(null, 'Opportunity', 'Amount', null, true, 60);

        Test.startTest();
        // The five-argument form every existing caller uses. It must not reset what the admin chose.
        PayForceObjectMappingService.saveMapping(null, 'Opportunity', 'ExpectedRevenue', null, true);
        Test.stopTest();

        Payment_Object_Mapping__c row = [
            SELECT Link_Validity_Days__c, Amount_Field_API_Name__c
            FROM Payment_Object_Mapping__c WHERE Object_API_Name__c = 'Opportunity'
        ];
        Assert.areEqual('ExpectedRevenue', row.Amount_Field_API_Name__c, 'The save itself went through.');
        Assert.areEqual(60, row.Link_Validity_Days__c.intValue(), 'But the window was not overwritten.');
    }

    @IsTest
    static void aWindowOutsideTheOfferedChoicesIsRefused() {
        Test.startTest();
        try {
            PayForceObjectMappingService.saveMappingWithLinkValidity(null, 'Opportunity', 'Amount', null, true, 5);
            Assert.fail('5 days is not one of the choices.');
        } catch (AuraHandledException e) {
            // expected
        }
        Test.stopTest();

        Assert.areEqual(0, [SELECT COUNT() FROM Payment_Object_Mapping__c], 'A refused save writes nothing.');
    }

    @IsTest
    static void everyOfferedChoiceIsAccepted() {
        Test.startTest();
        for (Integer days : new List<Integer>{ 1, 3, 7, 14, 30, 60, 90 }) {
            PayForceObjectMappingService.saveMappingWithLinkValidity(null, 'Opportunity', 'Amount', null, true, days);
            Payment_Object_Mapping__c row = [SELECT Link_Validity_Days__c FROM Payment_Object_Mapping__c LIMIT 1];
            Assert.areEqual(days, row.Link_Validity_Days__c.intValue());
        }
        Test.stopTest();
    }

    @IsTest
    static void aMappingWithNoStoredWindowReportsTheDefault() {
        PayForceObjectMappingService.SaveResult r =
            PayForceObjectMappingService.saveMappingWithLinkValidity(null, 'Opportunity', 'Amount', null, true, 30);
        // Blanked directly, as a mapping saved before the field existed would be.
        update new Payment_Object_Mapping__c(Id = r.developerName, Link_Validity_Days__c = null);

        Test.startTest();
        List<PayForceObjectMappingService.MappingRow> rows = PayForceObjectMappingService.getMappings();
        Test.stopTest();

        Assert.areEqual(7, rows[0].linkValidDays, 'A blank window is read as seven days, never as none.');
    }

    @IsTest
    static void effectiveWindowFallsBackForBlankAndForUnofferedValues() {
        Assert.areEqual(7, PayForceObjectMappingService.effectiveLinkValidityDays(null));
        Assert.areEqual(7, PayForceObjectMappingService.effectiveLinkValidityDays(0), 'Zero is not a mapped window.');
        Assert.areEqual(7, PayForceObjectMappingService.effectiveLinkValidityDays(5), 'A value nobody offered is not honoured.');
        Assert.areEqual(1, PayForceObjectMappingService.effectiveLinkValidityDays(1));
        Assert.areEqual(90, PayForceObjectMappingService.effectiveLinkValidityDays(90));
    }
}
