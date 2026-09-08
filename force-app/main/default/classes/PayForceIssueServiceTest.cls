/**
 * PayForceIssueServiceTest
 * ------------------------
 * Covers PayForceIssueService end to end: raising an issue, resolving one, and reading the issues
 * that hang off a payment.
 *
 * THE REFUSALS ARE THE POINT OF THIS CLASS. Nothing here moves money, but every refusal that fails
 * open puts a broken record in front of a support agent or a platform error in front of a payer:
 *   - an issue type outside the five legal values is refused by name, and so is a blank one;
 *   - a priority outside High/Medium/Low is refused, while a blank one quietly becomes Medium;
 *   - a contact email that is not an email address is refused HERE, so the payer never sees the
 *     platform's own INVALID_EMAIL_ADDRESS;
 *   - a payment that does not exist, or that sharing hides, is refused with one sentence that does
 *     not disclose which of the two it was;
 *   - a Case that is already closed cannot be closed again, which is what stops a double click
 *     restamping ClosedDate and firing the resolved notification at the payer twice.
 *
 * `raiseIssueDoesNotTreatBracesInACallerValueAsAPlaceholder` is the regression test for the message
 * builder. The refusal templates carry {0}/{1} markers and echo text a user typed; if that filling
 * ever went back through String.format, a payer typing `a{0}b` into the contact box would turn a
 * polite refusal into a System.StringException. The test asserts the braces come back verbatim.
 *
 * `resolveIssueKeepsTheNewestNoteWhenTheDescriptionIsAlreadyFull` pins the append-within-limit rule
 * from the other end: with a Description already at the 32000 character ceiling, the resolution note
 * must survive whole and the OLDEST text must be what gets trimmed.
 *
 * WHAT IS DELIBERATELY NOT ASSERTED
 *   The exact Case.Origin value. Origin is a STANDARD picklist whose shipped values are Phone, Email
 *   and Web; `GatewayForce Portal` only exists in an org where an administrator added it. The service
 *   resolves the value against the deployed picklist rather than hardcoding it, so the test asserts
 *   the CONTRACT - the stored Origin is whatever the service resolved, and that value is one the org
 *   actually deploys - rather than a literal that would make this class pass or fail on org config.
 *
 * Every record comes from PayForceTestDataFactory. Cases are never hand-rolled: the only thing in
 * this project that creates a GatewayForce issue is PayForceIssueService.raiseIssue, so that is what the
 * fixtures call, and a fixture that hand-built a Case would be testing a Case this flow never makes.
 */
@isTest
private class PayForceIssueServiceTest {
    // ---------------------------------------------------------------- the landscape

    /** Payment amounts double as the lookup key for a fixture: every one of them is unique. */
    private static final Decimal ISSUE_PAYMENT = 640.00;
    private static final Decimal FAILED_PAYMENT = 275.00;
    private static final Decimal SPARE_PAYMENT = 910.00;

    private static final String MERCHANT_NAME = 'Zephyr Coffee Roasters';

    // ---------------------------------------------------------------- contract values

    private static final String TYPE_WRONG_AMOUNT = 'Wrong Amount';
    private static final String TYPE_DUPLICATE = 'Duplicate Charge';
    private static final String TYPE_NOT_RECEIVED = 'Payment Not Received';

    /** ISSUE_TYPES rendered the way the refusal messages render it: alphabetical, comma separated. */
    private static final String EVERY_ISSUE_TYPE = 'Duplicate Charge, Other, Payment Not Received, Refund Request, Wrong Amount';

    /** PRIORITIES rendered the same way. */
    private static final String EVERY_PRIORITY = 'High, Low, Medium';

    private static final String CONTACT_EMAIL = 'payer@gatewayforce.test.invalid';
    private static final String REPORTER_WORDS = 'I was charged twice for one coffee subscription.';
    private static final String RESOLUTION_NOTE = 'Duplicate settled and the second charge refunded.';

    // ---------------------------------------------------------------- expected messages

    private static final String PAYMENT_ID_REQUIRED_MESSAGE = 'Select a payment before raising an issue against it.';
    private static final String PAYMENT_NOT_FOUND_MESSAGE = 'That payment no longer exists, or you do not have access to it.';
    private static final String PAYMENT_LOAD_FAILED_MESSAGE = 'That payment could not be loaded. Please try again, and contact your administrator if it keeps failing.';
    private static final String CASE_ID_REQUIRED_MESSAGE = 'Select an issue before resolving it.';
    private static final String CASE_NOT_FOUND_MESSAGE = 'That issue no longer exists, or you do not have access to it.';
    private static final String CASE_LOAD_FAILED_MESSAGE = 'That issue could not be loaded. Please try again, and contact your administrator if it keeps failing.';
    private static final String ISSUE_LIST_FAILED_MESSAGE = 'The issues on this payment could not be loaded. Please try again, and contact your administrator if it keeps failing.';

    private static final String AUDIT_EVENT_OTHER = 'Other';
    private static final String CASE_OBJECT_API_NAME = 'Case';

    /** Deployed length of the standard Case.Description long text area. */
    private static final Integer DESCRIPTION_MAX_LENGTH = 32000;

    @TestSetup
    static void createPaymentLandscape() {
        Merchant__c merchant = PayForceTestDataFactory.merchant();

        // The factory names every merchant "GatewayForce Test Merchant NNN". This one - still a factory
        // record - is renamed with a single-field update so the description block can be asserted
        // against a name no other fixture shares.
        merchant.Name = MERCHANT_NAME;
        update merchant;

        Gateway_Connection__c gateway = PayForceTestDataFactory.gateway(merchant, true);

        PayForceTestDataFactory.capturedPayment(merchant, gateway, ISSUE_PAYMENT);
        PayForceTestDataFactory.payment(merchant, gateway, FAILED_PAYMENT, 'Failed');
        PayForceTestDataFactory.capturedPayment(merchant, gateway, SPARE_PAYMENT);
    }

    // ================================================================================
    // raiseIssue - the happy path
    // ================================================================================

    @isTest
    static void raiseIssueCreatesACaseLinkedToThePayment() {
        Payment__c payment = paymentFor(ISSUE_PAYMENT);

        Test.startTest();
        Case issue = PayForceIssueService.raiseIssue(payment.Id, TYPE_WRONG_AMOUNT, 'High', REPORTER_WORDS, CONTACT_EMAIL);
        Test.stopTest();

        System.assertNotEquals(null, issue, 'raiseIssue returns the Case it created.');
        System.assertNotEquals(null, issue.Id, 'The Case was inserted, so it carries an Id.');
        System.assert(
            String.isNotBlank(issue.CaseNumber),
            'CaseNumber is an AutoNumber, so the Case must be re-queried after insert. Got: ' + issue.CaseNumber
        );
        System.assertEquals(
            'GatewayForce issue: ' + TYPE_WRONG_AMOUNT + ' on ' + payment.Name,
            issue.Subject,
            'The subject is fixed by the contract as "GatewayForce issue: {issueType} on {paymentName}".'
        );
        System.assertEquals('High', issue.Priority, 'The priority maps straight through from the caller.');
        System.assertEquals(CONTACT_EMAIL, issue.SuppliedEmail, 'The contact email is stored where support replies from.');
        System.assertEquals(false, issue.IsClosed, 'A newly raised issue is open.');

        Payment__c linked = [SELECT Id, Case__c FROM Payment__c WHERE Id = :payment.Id];
        System.assertEquals(issue.Id, linked.Case__c, 'Payment__c.Case__c is the link the contract asks this unit to create.');
    }

    @isTest
    static void raiseIssueCarriesTheDescriptionAndThePaymentReference() {
        Payment__c payment = paymentFor(ISSUE_PAYMENT);

        Test.startTest();
        Case issue = PayForceIssueService.raiseIssue(payment.Id, TYPE_WRONG_AMOUNT, 'Medium', REPORTER_WORDS, null);
        Test.stopTest();

        System.assert(
            issue.Description.contains(REPORTER_WORDS),
            'The reporter\'s own words must survive verbatim. Got: ' + issue.Description
        );
        System.assert(
            issue.Description.contains(payment.Name),
            'The payment reference the contract requires is the PAY- number. Got: ' + issue.Description
        );
        System.assert(
            issue.Description.contains(String.valueOf(payment.Id)),
            'The payment record id lets an agent open the payment straight from the Case.'
        );
        System.assert(
            issue.Description.contains('USD 640.00'),
            'The amount is rendered locale-independently as the currency code plus two decimals. Got: ' + issue.Description
        );
        System.assert(
            issue.Description.contains(MERCHANT_NAME),
            'The merchant behind the payment is named so the Case can be routed. Got: ' + issue.Description
        );
        System.assert(
            issue.Description.contains(TYPE_WRONG_AMOUNT),
            'The issue type is not a picklist on Case, so it has to travel in the body.'
        );
    }

    @isTest
    static void raiseIssueStampsAnOriginTheOrgActuallyDeploys() {
        Payment__c payment = paymentFor(ISSUE_PAYMENT);
        String resolvedOrigin = PayForceIssueService.resolveOrigin();

        Test.startTest();
        Case issue = PayForceIssueService.raiseIssue(payment.Id, TYPE_NOT_RECEIVED, 'Low', REPORTER_WORDS, null);
        Test.stopTest();

        System.assertEquals(
            resolvedOrigin,
            issue.Origin,
            'The stored Origin is whatever the service resolved against the deployed Case.Origin picklist.'
        );

        if (resolvedOrigin != null) {
            Set<String> deployed = new Set<String>();
            for (Schema.PicklistEntry entry : Case.Origin.getDescribe().getPicklistValues()) {
                if (entry.isActive()) {
                    deployed.add(entry.getValue());
                }
            }
            System.assert(
                deployed.contains(resolvedOrigin),
                'The service must never stamp an Origin the picklist does not carry. Got: ' + resolvedOrigin
            );
        }
    }

    @isTest
    static void raiseIssueMatchesTheIssueTypeCaseInsensitively() {
        Payment__c payment = paymentFor(ISSUE_PAYMENT);

        Test.startTest();
        Case issue = PayForceIssueService.raiseIssue(payment.Id, 'duplicate charge', 'Low', REPORTER_WORDS, null);
        Test.stopTest();

        System.assertEquals(
            'GatewayForce issue: ' + TYPE_DUPLICATE + ' on ' + payment.Name,
            issue.Subject,
            'A lower-case issue type is accepted and stored in its canonical casing.'
        );
    }

    @isTest
    static void raiseIssueAcceptsEveryLegalIssueType() {
        Payment__c payment = paymentFor(ISSUE_PAYMENT);
        List<String> legalTypes = new List<String>(PayForceIssueService.ISSUE_TYPES);
        legalTypes.sort();

        Test.startTest();
        Map<String, Id> caseIdByType = new Map<String, Id>();
        for (String legalType : legalTypes) {
            // One DML-bearing call per legal type. The loop is in the TEST, not in the service:
            // raiseIssue is a single-record entry point with a fixed query and DML cost.
            caseIdByType.put(legalType, PayForceIssueService.raiseIssue(payment.Id, legalType, 'Low', REPORTER_WORDS, null).Id);
        }
        Test.stopTest();

        System.assertEquals(5, caseIdByType.size(), 'All five contract issue types must be accepted.');

        Map<Id, Case> raised = new Map<Id, Case>([SELECT Id, Subject FROM Case WHERE Id IN :caseIdByType.values()]);
        for (String legalType : legalTypes) {
            System.assertEquals(
                'GatewayForce issue: ' + legalType + ' on ' + payment.Name,
                raised.get(caseIdByType.get(legalType)).Subject,
                'Each legal type reaches the subject line unchanged.'
            );
        }
    }

    @isTest
    static void raiseIssueDefaultsABlankPriorityToMedium() {
        Payment__c payment = paymentFor(ISSUE_PAYMENT);

        Test.startTest();
        Case issue = PayForceIssueService.raiseIssue(payment.Id, TYPE_WRONG_AMOUNT, '   ', REPORTER_WORDS, null);
        Test.stopTest();

        System.assertEquals('Medium', issue.Priority, 'A blank priority is the documented default of Medium, not a refusal.');
    }

    @isTest
    static void raiseIssueAcceptsABlankDescription() {
        Payment__c payment = paymentFor(ISSUE_PAYMENT);

        Test.startTest();
        Case issue = PayForceIssueService.raiseIssue(payment.Id, TYPE_NOT_RECEIVED, 'High', null, null);
        Test.stopTest();

        System.assert(
            issue.Description.contains('No description was supplied by the reporter.'),
            'A blank description is recorded as such rather than left empty. Got: ' + issue.Description
        );
        System.assert(
            issue.Description.contains(payment.Name),
            'The payment reference is written whether or not the reporter typed anything.'
        );
    }

    @isTest
    static void raiseIssueRepointsTheLinkWhenASecondIssueIsRaised() {
        Payment__c payment = paymentFor(SPARE_PAYMENT);

        Test.startTest();
        Case first = PayForceIssueService.raiseIssue(payment.Id, TYPE_WRONG_AMOUNT, 'Low', 'First report.', null);
        Case second = PayForceIssueService.raiseIssue(payment.Id, TYPE_DUPLICATE, 'High', 'Second report.', null);
        Test.stopTest();

        System.assertNotEquals(first.Id, second.Id, 'A second report is a second Case, not an edit of the first.');

        Payment__c linked = [SELECT Id, Case__c FROM Payment__c WHERE Id = :payment.Id];
        System.assertEquals(
            second.Id,
            linked.Case__c,
            'The single lookup holds the newest issue - documented in the service header as one link per payment.'
        );
        System.assertEquals(
            2,
            [SELECT COUNT() FROM Case WHERE Id IN (:first.Id, :second.Id)],
            'Both Cases survive; only the link moved.'
        );
    }

    @isTest
    static void raiseIssueWritesAnAuditRow() {
        Payment__c payment = paymentFor(ISSUE_PAYMENT);

        Test.startTest();
        Case issue = PayForceIssueService.raiseIssue(payment.Id, TYPE_WRONG_AMOUNT, 'High', REPORTER_WORDS, CONTACT_EMAIL);
        Test.stopTest();

        // Located by content rather than by position. Other units audit against a Case too - UNIT 6
        // writes a notification for the same record - so "the newest row" is not a safe handle on the
        // row this method wrote.
        Audit_Log__c raiseEntry = auditRowContaining(issue.Id, 'raised against payment');
        System.assertNotEquals(null, raiseEntry, 'Raising an issue is audited, per the contract.');
        System.assertEquals(AUDIT_EVENT_OTHER, raiseEntry.Event_Type__c, 'The contract fixes the event type as Other.');
        System.assertEquals(CASE_OBJECT_API_NAME, raiseEntry.Affected_Object__c, 'The audited record is the Case.');
        System.assert(
            raiseEntry.Detail__c.contains(issue.CaseNumber),
            'The audit detail names the issue by its case number. Got: ' + raiseEntry.Detail__c
        );
        System.assert(
            raiseEntry.Detail__c.contains(payment.Name),
            'The audit detail names the payment the issue is about. Got: ' + raiseEntry.Detail__c
        );
        System.assert(
            !raiseEntry.Detail__c.contains(CONTACT_EMAIL),
            'The audit trail records that an address was supplied, never the address itself. Got: ' + raiseEntry.Detail__c
        );
        System.assert(
            raiseEntry.Detail__c.contains('Contact email supplied: yes'),
            'The audit trail still records THAT an address was given. Got: ' + raiseEntry.Detail__c
        );
    }

    @isTest
    static void raiseIssueWorksOnAPaymentThatNeverSucceeded() {
        Payment__c failed = paymentFor(FAILED_PAYMENT);

        Test.startTest();
        Case issue = PayForceIssueService.raiseIssue(failed.Id, TYPE_NOT_RECEIVED, 'High', REPORTER_WORDS, null);
        Test.stopTest();

        System.assertNotEquals(
            null,
            issue.Id,
            'There is no payment-status guard by design: a Failed payment is exactly what a payer complains about.'
        );
        System.assert(
            issue.Description.contains('Payment status: Failed'),
            'The body tells the agent what state the payment is in. Got: ' + issue.Description
        );
    }

    // ================================================================================
    // raiseIssue - the refusals
    // ================================================================================

    @isTest
    static void raiseIssueRejectsANullPaymentId() {
        Test.startTest();
        try {
            PayForceIssueService.raiseIssue(null, TYPE_WRONG_AMOUNT, 'High', REPORTER_WORDS, null);
            System.assert(false, 'An issue with no payment behind it must be refused.');
        } catch (PayForceIssueService.PayForceIssueException e) {
            System.assertEquals(PAYMENT_ID_REQUIRED_MESSAGE, e.getMessage(), 'The refusal names what is missing.');
        }
        Test.stopTest();

        System.assertEquals(0, [SELECT COUNT() FROM Case], 'A refused request writes nothing at all.');
    }

    @isTest
    static void raiseIssueRejectsAPaymentThatNoLongerExists() {
        Payment__c doomed = paymentFor(SPARE_PAYMENT);
        Id goneId = doomed.Id;
        delete doomed;

        Test.startTest();
        try {
            PayForceIssueService.raiseIssue(goneId, TYPE_WRONG_AMOUNT, 'High', REPORTER_WORDS, null);
            System.assert(false, 'A payment that no longer exists must be refused.');
        } catch (PayForceIssueService.PayForceIssueException e) {
            System.assertEquals(
                PAYMENT_NOT_FOUND_MESSAGE,
                e.getMessage(),
                'Deleted and sharing-hidden get the same sentence, so the message discloses nothing.'
            );
        }
        Test.stopTest();
    }

    @isTest
    static void raiseIssueRejectsAnUnknownIssueType() {
        Payment__c payment = paymentFor(ISSUE_PAYMENT);

        Test.startTest();
        try {
            PayForceIssueService.raiseIssue(payment.Id, 'Chargeback', 'High', REPORTER_WORDS, null);
            System.assert(false, 'Only the five contract issue types are legal.');
        } catch (PayForceIssueService.PayForceIssueException e) {
            System.assertEquals(
                'The value "Chargeback" is not a valid issue type. Choose one of: ' + EVERY_ISSUE_TYPE + '.',
                e.getMessage(),
                'The refusal names the value and lists what is legal.'
            );
        }
        Test.stopTest();

        System.assertEquals(0, [SELECT COUNT() FROM Case], 'The type is checked before anything is written.');
    }

    @isTest
    static void raiseIssueRejectsABlankIssueType() {
        Payment__c payment = paymentFor(ISSUE_PAYMENT);

        Test.startTest();
        try {
            PayForceIssueService.raiseIssue(payment.Id, '  ', 'High', REPORTER_WORDS, null);
            System.assert(false, 'An issue with no type is not a report of anything.');
        } catch (PayForceIssueService.PayForceIssueException e) {
            System.assertEquals(
                'Choose an issue type. The valid types are: ' + EVERY_ISSUE_TYPE + '.',
                e.getMessage(),
                'A blank type is asked for rather than echoed back as an invalid value.'
            );
        }
        Test.stopTest();
    }

    @isTest
    static void raiseIssueRejectsAnUnknownPriority() {
        Payment__c payment = paymentFor(ISSUE_PAYMENT);

        Test.startTest();
        try {
            PayForceIssueService.raiseIssue(payment.Id, TYPE_WRONG_AMOUNT, 'Urgent', REPORTER_WORDS, null);
            System.assert(false, 'The contract maps High, Medium and Low and nothing else.');
        } catch (PayForceIssueService.PayForceIssueException e) {
            System.assertEquals(
                'The value "Urgent" is not a valid priority. Choose one of: ' + EVERY_PRIORITY + '.',
                e.getMessage(),
                'The refusal names the value and lists what is legal.'
            );
        }
        Test.stopTest();
    }

    @isTest
    static void raiseIssueRejectsAnInvalidContactEmail() {
        Payment__c payment = paymentFor(ISSUE_PAYMENT);

        Test.startTest();
        try {
            PayForceIssueService.raiseIssue(payment.Id, TYPE_WRONG_AMOUNT, 'High', REPORTER_WORDS, 'not-an-email');
            System.assert(false, 'A malformed address must be refused here, not by the platform.');
        } catch (PayForceIssueService.PayForceIssueException e) {
            System.assertEquals(
                'The contact email address "not-an-email" is not a valid email address.',
                e.getMessage(),
                'The payer gets a sentence, not INVALID_EMAIL_ADDRESS.'
            );
        }
        Test.stopTest();

        System.assertEquals(0, [SELECT COUNT() FROM Case], 'The address is checked before anything is written.');
    }

    @isTest
    static void raiseIssueDoesNotTreatBracesInACallerValueAsAPlaceholder() {
        Payment__c payment = paymentFor(ISSUE_PAYMENT);

        Test.startTest();
        try {
            PayForceIssueService.raiseIssue(payment.Id, TYPE_WRONG_AMOUNT, 'High', REPORTER_WORDS, 'a{0}b');
            System.assert(false, 'That is not an email address, so it must be refused.');
        } catch (PayForceIssueService.PayForceIssueException e) {
            System.assertEquals(
                'The contact email address "a{0}b" is not a valid email address.',
                e.getMessage(),
                'Braces typed by a user come back verbatim. If this ever went through String.format again, ' +
                    'MessageFormat would substitute or throw instead of refusing politely.'
            );
        }
        Test.stopTest();
    }

    @isTest
    static void raiseIssueNeverLeaksARawPlatformExceptionForAWrongObjectId() {
        // A Case Id where a Payment__c Id belongs. Whether the platform rejects the bind or simply
        // matches nothing, the caller must get one of the two vetted sentences and never a
        // QueryException, because these messages are shown to a user unedited.
        Payment__c payment = paymentFor(ISSUE_PAYMENT);
        Case issue = PayForceIssueService.raiseIssue(payment.Id, TYPE_WRONG_AMOUNT, 'High', REPORTER_WORDS, null);

        Test.startTest();
        try {
            PayForceIssueService.raiseIssue(issue.Id, TYPE_WRONG_AMOUNT, 'High', REPORTER_WORDS, null);
            System.assert(false, 'A Case Id is not a payment, so this cannot succeed.');
        } catch (PayForceIssueService.PayForceIssueException e) {
            System.assert(
                e.getMessage() == PAYMENT_NOT_FOUND_MESSAGE || e.getMessage() == PAYMENT_LOAD_FAILED_MESSAGE,
                'The caller gets a vetted sentence whichever way the platform reacts. Got: ' + e.getMessage()
            );
        }
        Test.stopTest();
    }

    // ================================================================================
    // resolveIssue
    // ================================================================================

    @isTest
    static void resolveIssueClosesTheCaseAndRecordsTheNote() {
        Payment__c payment = paymentFor(ISSUE_PAYMENT);
        Case raised = PayForceIssueService.raiseIssue(payment.Id, TYPE_DUPLICATE, 'High', REPORTER_WORDS, CONTACT_EMAIL);

        Test.startTest();
        Case resolved = PayForceIssueService.resolveIssue(raised.Id, RESOLUTION_NOTE);
        Test.stopTest();

        System.assertEquals(raised.Id, resolved.Id, 'resolveIssue returns the same Case it closed.');
        System.assertEquals(true, resolved.IsClosed, 'IsClosed is the platform deciding the status really is a closed one.');
        System.assertEquals(
            PayForceIssueService.closedCaseStatus(),
            resolved.Status,
            'The status written is the one resolved from CaseStatus, not a hardcoded literal.'
        );
        System.assert(
            resolved.Description.contains(RESOLUTION_NOTE),
            'The resolution note is recorded on the Case. Got: ' + resolved.Description
        );
        System.assert(
            resolved.Description.contains(REPORTER_WORDS),
            'Nothing the payer wrote is overwritten by the answer. Got: ' + resolved.Description
        );
        System.assert(
            resolved.Description.contains('--- Resolution recorded '),
            'The note sits under an attributed, timestamped heading. Got: ' + resolved.Description
        );
        System.assert(
            resolved.Description.contains('GMT'),
            'The heading is stamped in GMT so the Case reads the same to every agent.'
        );
    }

    @isTest
    static void resolveIssueAcceptsABlankNote() {
        Payment__c payment = paymentFor(ISSUE_PAYMENT);
        Case raised = PayForceIssueService.raiseIssue(payment.Id, TYPE_DUPLICATE, 'Low', REPORTER_WORDS, null);

        Test.startTest();
        Case resolved = PayForceIssueService.resolveIssue(raised.Id, null);
        Test.stopTest();

        System.assertEquals(true, resolved.IsClosed, 'A missing note is no reason to leave an issue open.');
        System.assert(
            resolved.Description.contains('No resolution note was supplied.'),
            'The absence of a note is itself recorded. Got: ' + resolved.Description
        );
    }

    @isTest
    static void resolveIssueRefusesACaseThatIsAlreadyClosed() {
        Payment__c payment = paymentFor(ISSUE_PAYMENT);
        Case raised = PayForceIssueService.raiseIssue(payment.Id, TYPE_DUPLICATE, 'High', REPORTER_WORDS, null);
        Case closed = PayForceIssueService.resolveIssue(raised.Id, RESOLUTION_NOTE);
        Integer descriptionLengthAfterFirstClose = closed.Description.length();

        Test.startTest();
        try {
            PayForceIssueService.resolveIssue(raised.Id, 'A second attempt from a double click.');
            System.assert(false, 'Closing a closed issue must be refused.');
        } catch (PayForceIssueService.PayForceIssueException e) {
            System.assertEquals(
                'That issue is already closed. Its status is ' + closed.Status + '.',
                e.getMessage(),
                'The refusal names the status it found.'
            );
        }
        Test.stopTest();

        Case unchanged = [SELECT Id, Description FROM Case WHERE Id = :raised.Id];
        System.assertEquals(
            descriptionLengthAfterFirstClose,
            unchanged.Description.length(),
            'The second attempt writes nothing at all - not merely a complaint, no second note either.'
        );
    }

    @isTest
    static void resolveIssueRejectsANullCaseId() {
        Test.startTest();
        try {
            PayForceIssueService.resolveIssue(null, RESOLUTION_NOTE);
            System.assert(false, 'Resolving nothing must be refused.');
        } catch (PayForceIssueService.PayForceIssueException e) {
            System.assertEquals(CASE_ID_REQUIRED_MESSAGE, e.getMessage(), 'The refusal names what is missing.');
        }
        Test.stopTest();
    }

    @isTest
    static void resolveIssueRejectsACaseThatNoLongerExists() {
        Payment__c payment = paymentFor(ISSUE_PAYMENT);
        Case raised = PayForceIssueService.raiseIssue(payment.Id, TYPE_DUPLICATE, 'High', REPORTER_WORDS, null);
        Id goneId = raised.Id;
        delete raised;

        Test.startTest();
        try {
            PayForceIssueService.resolveIssue(goneId, RESOLUTION_NOTE);
            System.assert(false, 'A deleted issue cannot be resolved.');
        } catch (PayForceIssueService.PayForceIssueException e) {
            System.assertEquals(CASE_NOT_FOUND_MESSAGE, e.getMessage(), 'Deleted and hidden get the same sentence.');
        }
        Test.stopTest();
    }

    @isTest
    static void resolveIssueNeverLeaksARawPlatformExceptionForAWrongObjectId() {
        Payment__c payment = paymentFor(ISSUE_PAYMENT);

        Test.startTest();
        try {
            PayForceIssueService.resolveIssue(payment.Id, RESOLUTION_NOTE);
            System.assert(false, 'A payment is not an issue, so this cannot succeed.');
        } catch (PayForceIssueService.PayForceIssueException e) {
            System.assert(
                e.getMessage() == CASE_NOT_FOUND_MESSAGE || e.getMessage() == CASE_LOAD_FAILED_MESSAGE,
                'The caller gets a vetted sentence whichever way the platform reacts. Got: ' + e.getMessage()
            );
        }
        Test.stopTest();
    }

    @isTest
    static void resolveIssueKeepsTheNewestNoteWhenTheDescriptionIsAlreadyFull() {
        Payment__c payment = paymentFor(ISSUE_PAYMENT);
        // A body that fills Case.Description to its 32000 character ceiling before a note is added.
        String hugeReport = 'x'.repeat(DESCRIPTION_MAX_LENGTH);
        Case raised = PayForceIssueService.raiseIssue(payment.Id, TYPE_DUPLICATE, 'High', hugeReport, null);
        System.assertEquals(
            DESCRIPTION_MAX_LENGTH,
            raised.Description.length(),
            'The raised body is trimmed to the deployed field length rather than failing the insert.'
        );

        Test.startTest();
        Case resolved = PayForceIssueService.resolveIssue(raised.Id, RESOLUTION_NOTE);
        Test.stopTest();

        System.assertEquals(
            DESCRIPTION_MAX_LENGTH,
            resolved.Description.length(),
            'The description still fits the deployed field exactly.'
        );
        System.assert(
            resolved.Description.endsWith(RESOLUTION_NOTE),
            'The newest note survives whole; it is the OLDEST text that gets trimmed to make room.'
        );
    }

    @isTest
    static void resolveIssueWritesAnAuditRow() {
        Payment__c payment = paymentFor(ISSUE_PAYMENT);
        Case raised = PayForceIssueService.raiseIssue(payment.Id, TYPE_DUPLICATE, 'High', REPORTER_WORDS, null);
        Integer auditRowsAfterRaise = auditRowsFor(raised.Id).size();

        Test.startTest();
        Case resolved = PayForceIssueService.resolveIssue(raised.Id, RESOLUTION_NOTE);
        Test.stopTest();

        List<Audit_Log__c> entries = auditRowsFor(resolved.Id);
        System.assert(
            entries.size() > auditRowsAfterRaise,
            'Resolving an issue is audited as well as raising one. Rows before: ' + auditRowsAfterRaise + ', after: ' + entries.size()
        );

        Audit_Log__c resolveEntry = auditRowContaining(resolved.Id, RESOLUTION_NOTE);
        System.assertNotEquals(null, resolveEntry, 'The resolution note is what the audit row is for.');
        System.assertEquals(AUDIT_EVENT_OTHER, resolveEntry.Event_Type__c, 'The contract fixes the event type as Other.');
        System.assertEquals(CASE_OBJECT_API_NAME, resolveEntry.Affected_Object__c, 'The audited record is the Case.');
        System.assert(
            resolveEntry.Detail__c.contains(resolved.CaseNumber),
            'The audit detail names the issue by its case number. Got: ' + resolveEntry.Detail__c
        );
    }

    // ================================================================================
    // issuesForPayment
    // ================================================================================

    @isTest
    static void issuesForPaymentReturnsTheLinkedIssue() {
        Payment__c payment = paymentFor(ISSUE_PAYMENT);
        Case raised = PayForceIssueService.raiseIssue(payment.Id, TYPE_WRONG_AMOUNT, 'High', REPORTER_WORDS, null);

        Test.startTest();
        List<Case> issues = PayForceIssueService.issuesForPayment(payment.Id);
        Test.stopTest();

        System.assertEquals(1, issues.size(), 'The payment carries exactly the issue that was raised against it.');
        System.assertEquals(raised.Id, issues[0].Id, 'And it is that issue, not another payment\'s.');
        System.assert(String.isNotBlank(issues[0].CaseNumber), 'The row carries the case number the panel shows.');
        System.assertEquals(false, issues[0].IsClosed, 'An open issue reads as open.');
    }

    @isTest
    static void issuesForPaymentIsEmptyWhenNothingHasBeenRaised() {
        Payment__c payment = paymentFor(ISSUE_PAYMENT);

        Test.startTest();
        List<Case> issues = PayForceIssueService.issuesForPayment(payment.Id);
        Test.stopTest();

        System.assertEquals(0, issues.size(), 'A payment nobody complained about has no issues.');
    }

    @isTest
    static void issuesForPaymentIsEmptyForANullOrUnknownPayment() {
        Payment__c doomed = paymentFor(SPARE_PAYMENT);
        Id goneId = doomed.Id;
        delete doomed;

        Test.startTest();
        List<Case> forNull = PayForceIssueService.issuesForPayment(null);
        List<Case> forGone = PayForceIssueService.issuesForPayment(goneId);
        Test.stopTest();

        System.assertEquals(0, forNull.size(), 'A null id is an empty panel, not a refusal - a wire fires before the id resolves.');
        System.assertEquals(0, forGone.size(), 'A payment that is gone shows no issues rather than erroring.');
    }

    @isTest
    static void issuesForPaymentSurvivesAWrongObjectIdWithoutLeakingAnException() {
        Payment__c payment = paymentFor(ISSUE_PAYMENT);
        Case raised = PayForceIssueService.raiseIssue(payment.Id, TYPE_WRONG_AMOUNT, 'High', REPORTER_WORDS, null);

        Test.startTest();
        Boolean refusedSafely = true;
        List<Case> issues = new List<Case>();
        try {
            issues = PayForceIssueService.issuesForPayment(raised.Id);
        } catch (PayForceIssueService.PayForceIssueException e) {
            System.assertEquals(
                ISSUE_LIST_FAILED_MESSAGE,
                e.getMessage(),
                'Even the read path hands back a vetted sentence rather than a QueryException.'
            );
            refusedSafely = false;
        }
        Test.stopTest();

        if (refusedSafely) {
            System.assertEquals(0, issues.size(), 'A Case Id is not a payment, so nothing matches.');
        }
    }

    // ================================================================================
    // VALUE RESOLUTION
    // ================================================================================

    @isTest
    static void closedCaseStatusResolvesToAStatusTheOrgTreatsAsClosed() {
        Test.startTest();
        String resolved = PayForceIssueService.closedCaseStatus();
        Test.stopTest();

        System.assert(String.isNotBlank(resolved), 'A closed status must always resolve to something.');

        Set<String> closedLabels = new Set<String>();
        for (CaseStatus status : [SELECT MasterLabel FROM CaseStatus WHERE IsClosed = TRUE]) {
            closedLabels.add(status.MasterLabel);
        }
        System.assert(
            closedLabels.isEmpty() || closedLabels.contains(resolved),
            'The resolved status is one the org actually marks as closed. Got: ' + resolved + ' from ' + closedLabels
        );
    }

    @isTest
    static void resolveOriginIsCachedAndStable() {
        Test.startTest();
        String first = PayForceIssueService.resolveOrigin();
        String second = PayForceIssueService.resolveOrigin();
        Test.stopTest();

        System.assertEquals(first, second, 'The describe is resolved once per transaction and cached.');
    }

    // ================================================================================
    // HELPERS
    // ================================================================================

    /**
     * The fixture payment with that amount. Amounts are unique across the landscape, so the amount
     * is a stable key - the PAY- AutoNumber is not knowable from a test.
     */
    private static Payment__c paymentFor(Decimal amount) {
        return [
            SELECT Id, Name, Amount__c, Currency__c, Status__c, Case__c, Merchant__c
            FROM Payment__c
            WHERE Amount__c = :amount
            LIMIT 1
        ];
    }

    /** Every audit row written against one Case, newest first. */
    private static List<Audit_Log__c> auditRowsFor(Id caseId) {
        return [
            SELECT Id, Event_Type__c, Affected_Record__c, Affected_Object__c, Detail__c
            FROM Audit_Log__c
            WHERE Affected_Record__c = :String.valueOf(caseId)
            ORDER BY Timestamp__c DESC, CreatedDate DESC
        ];
    }

    /**
     * The single audit row against this Case whose Detail__c carries the supplied fragment.
     * Fails the test itself when there is not exactly one, so the caller can assert on the row
     * rather than on a list length first.
     */
    private static Audit_Log__c auditRowContaining(Id caseId, String fragment) {
        List<Audit_Log__c> matches = new List<Audit_Log__c>();
        for (Audit_Log__c row : auditRowsFor(caseId)) {
            if (row.Detail__c != null && row.Detail__c.contains(fragment)) {
                matches.add(row);
            }
        }
        System.assertEquals(
            1,
            matches.size(),
            'Expected exactly one audit row on case ' + caseId + ' carrying "' + fragment + '", found ' + matches.size()
        );
        return matches[0];
    }
}