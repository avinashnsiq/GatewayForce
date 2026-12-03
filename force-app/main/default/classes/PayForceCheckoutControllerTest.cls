/**
 * PayForceCheckoutControllerTest
 * ------------------------------
 * Covers PayForceCheckoutController end to end.
 *
 * getCheckoutContext: a live link, and each of the five rejection branches with its exact
 * user-facing wording - a blank token, an unknown token, an inactive link, an expired link and a
 * link whose uses are spent. Plus theme resolution: the merchant's Site_Configuration__c, the
 * Inverted fallback when there is no configuration, font-family resolution, and the hex guard that
 * stops a malformed colour reaching the LWC's inline style.
 *
 * authorizePayment: the success path writing an Authorized Payment__c, the gateway failure path
 * writing a Failed Payment__c carrying the response code, a 200-with-a-decline, a rejected link that
 * never reaches the wire, and a merchant with no active gateway connection.
 *
 * All records come from PayForceTestDataFactory. Every callout test installs PayForceGatewayMock.
 * Every test method asserts.
 *
 * The security tests are deliberate. They prove the negatives that matter on this platform: nothing
 * PAN-shaped ever reaches the request body, only the opaque payment method token travels, that token
 * is never written to a record or to the audit trail, and an invalid link discloses no order detail.
 */
@isTest
private class PayForceCheckoutControllerTest {
    // ---------------------------------------------------------------- exact contract wording

    private static final String INVALID_LINK_MESSAGE = 'This payment link is not valid.';
    private static final String INACTIVE_LINK_MESSAGE = 'This payment link is no longer active.';
    private static final String EXPIRED_LINK_MESSAGE = 'This payment link has expired.';
    private static final String USED_LINK_MESSAGE = 'This payment link has already been used.';
    private static final String NO_ACTIVE_GATEWAY_MESSAGE = 'No active gateway connection is configured for this merchant.';

    // ---------------------------------------------------------------- the Inverted theme

    private static final String INVERTED_GROUND = '#F7F8F0';
    private static final String INVERTED_CARD = '#355872';
    private static final String INVERTED_ACCENT = '#9CD5FF';
    private static final String INVERTED_MUTED = '#7AAACE';
    private static final String SYSTEM_FONT_STACK = '-apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, Helvetica, Arial, sans-serif';
    private static final String GEORGIA_FONT_STACK = 'Georgia, "Times New Roman", serif';

    // ---------------------------------------------------------------- fixtures

    private static final Decimal AMOUNT = 249.99;
    private static final String LIVE_TOKEN = 'pf_link_token_live_4c1d90ab';
    private static final String UNKNOWN_TOKEN = 'pf_link_token_that_was_never_minted';

    /** Opaque test tokens. Nothing here is, or resembles, a real instrument. */
    private static final String PAYMENT_METHOD_TOKEN = 'pm_opaque_test_7b3e51cd';
    private static final String TRANSACTION_TOKEN = 'txn_opaque_test_2f9a64de';

    private static final String APPROVED_BODY =
        '{"success":true,"transactionToken":"' + TRANSACTION_TOKEN + '","responseCode":"approved"}';
    private static final String DECLINE_BODY =
        '{"success":false,"responseCode":"card_declined","errorMessage":"The issuing bank declined this authorisation."}';
    private static final String HTTP_ERROR_BODY = '{"error":"payment_required","message":"Insufficient funds."}';

    /** Twelve to nineteen consecutive digits - the shape of a card number. */
    private static final Pattern PAN_SHAPED_DIGIT_RUN = Pattern.compile('[0-9]{12,19}');

    /** One merchant, one request, one link, optionally one active gateway and one site configuration. */
    private class Scenario {
        Merchant__c merchant;
        Gateway_Connection__c gateway;
        Site_Configuration__c configuration;
        Payment_Request__c request;
        Payment_Link__c link;
    }

    private static Scenario scenario(Boolean withActiveGateway, Boolean withSiteConfiguration) {
        Scenario s = new Scenario();
        s.merchant = PayForceTestDataFactory.merchant();
        if (withActiveGateway) {
            s.gateway = PayForceTestDataFactory.gateway(s.merchant, true);
        }
        if (withSiteConfiguration) {
            s.configuration = PayForceTestDataFactory.siteConfig(s.merchant);
        }
        s.request = PayForceTestDataFactory.request(s.merchant, AMOUNT);
        s.link = PayForceTestDataFactory.link(s.request, LIVE_TOKEN);
        return s;
    }

    private static PayForceGatewayMock installMock(Integer statusCode, String body) {
        PayForceGatewayMock mock = new PayForceGatewayMock(statusCode, body);
        Test.setMock(HttpCalloutMock.class, mock);
        return mock;
    }

    private static List<Payment__c> allPayments() {
        return [
            SELECT
                Id,
                Status__c,
                Capture_Type__c,
                Amount__c,
                Currency__c,
                Merchant__c,
                Gateway_Connection__c,
                Initiation_Channel__c,
                Payment_Method_Type__c,
                Gateway_Transaction_Token__c,
                Gateway_Response_Code__c,
                Gateway_Error_Message__c
            FROM Payment__c
        ];
    }

    private static Payment_Link__c reloadLink(Id linkId) {
        return [SELECT Id, Status__c, Use_Count__c, Max_Allowed_Uses__c FROM Payment_Link__c WHERE Id = :linkId];
    }

    private static Payment_Request__c reloadRequest(Id requestId) {
        return [SELECT Id, Status__c, Payment__c FROM Payment_Request__c WHERE Id = :requestId];
    }

    // ================================================================ getCheckoutContext - valid

    @isTest
    static void getCheckoutContextReturnsAValidContextForALiveLink() {
        Scenario s = scenario(false, true);

        Test.startTest();
        PayForceCheckoutController.CheckoutContext context = PayForceCheckoutController.getCheckoutContext(LIVE_TOKEN);
        Test.stopTest();

        System.assertEquals(true, context.valid, 'A live, unexpired, unused link must resolve as valid.');
        System.assertEquals(null, context.invalidReason, 'A valid context must carry no rejection reason.');
        System.assertEquals(s.merchant.Name, context.merchantName, 'The merchant name must come from the linked merchant.');
        System.assertEquals(AMOUNT, context.amount.setScale(2), 'The amount must come from the Payment_Request__c.');
        System.assertEquals('USD', context.currencyCode, 'The currency must come from the merchant default currency.');
        System.assertEquals(
            [SELECT Name FROM Payment_Request__c WHERE Id = :s.request.Id].Name,
            context.invoiceReference,
            'The invoice reference must be the Payment_Request__c auto number.'
        );
        System.assertEquals(Date.today().addDays(14), context.dueDate, 'The due date must come from the Payment_Request__c.');
        System.assertEquals('Auto', context.captureType, 'Capture is automatic, so the checkout says the money is taken at once.');
        System.assertEquals('Single Card', context.layout, 'The layout must come from Checkout_Layout__c.');
    }

    @isTest
    static void getCheckoutContextBuildsTheThemeFromTheMerchantSiteConfiguration() {
        scenario(false, true);

        Test.startTest();
        PayForceCheckoutController.CheckoutContext context = PayForceCheckoutController.getCheckoutContext(LIVE_TOKEN);
        Test.stopTest();

        Map<String, String> theme = context.theme;
        System.assertEquals(
            8,
            theme.size(),
            'The theme map carries eight keys: ground, card, ink, pageInk, btnInk, muted, accent, font. '
                + 'pageInk joined them when the checkout gained chrome outside the card - a header and a '
                + 'footer sit on the ground, not on the card, and reusing the card ink there is unreadable '
                + 'the moment the two colours differ.'
        );
        System.assertEquals(INVERTED_GROUND, theme.get('ground'), 'ground comes from Background_Color__c.');
        System.assertEquals(INVERTED_CARD, theme.get('card'), 'card comes from Primary_Color__c.');
        /*
         * ink is read off the card, not copied from the ground. It used to be the ground, which
         * only contrasted while the card was dark - a white card produced white text on white.
         */
        System.assertEquals('#FFFFFF', theme.get('ink'), 'A dark navy card takes white ink.');
        System.assertNotEquals(theme.get('card'), theme.get('ink'), 'Ink can never match its surface.');
        System.assertEquals('#16171A', theme.get('btnInk'), 'The pale accent button takes dark label text.');
        System.assertEquals(INVERTED_MUTED, theme.get('muted'), 'muted comes from Muted_Color__c.');
        System.assertEquals(INVERTED_ACCENT, theme.get('accent'), 'accent comes from Accent_Color__c.');
        System.assertEquals(SYSTEM_FONT_STACK, theme.get('font'), 'Inter resolves to the system stack - CSP blocks web fonts.');
    }

    @isTest
    static void getCheckoutContextFallsBackToTheInvertedThemeWithoutASiteConfiguration() {
        scenario(false, false);

        Test.startTest();
        PayForceCheckoutController.CheckoutContext context = PayForceCheckoutController.getCheckoutContext(LIVE_TOKEN);
        Test.stopTest();

        System.assertEquals(true, context.valid, 'A missing site configuration does not invalidate the link.');
        System.assertEquals(INVERTED_GROUND, context.theme.get('ground'), 'The Inverted ground is the fallback.');
        System.assertEquals(INVERTED_CARD, context.theme.get('card'), 'The Inverted card surface is the fallback.');
        System.assertEquals(INVERTED_MUTED, context.theme.get('muted'), 'The Inverted muted colour is the fallback.');
        System.assertEquals(INVERTED_ACCENT, context.theme.get('accent'), 'The Inverted accent is the fallback.');
        System.assertEquals(SYSTEM_FONT_STACK, context.theme.get('font'), 'The system stack is the font fallback.');
        System.assertEquals('Single Card', context.layout, 'Single Card is the layout fallback.');
    }

    @isTest
    static void getCheckoutContextResolvesGeorgiaToASerifStack() {
        Scenario s = scenario(false, true);
        update new Site_Configuration__c(Id = s.configuration.Id, Font_Family__c = 'Georgia');

        Test.startTest();
        PayForceCheckoutController.CheckoutContext context = PayForceCheckoutController.getCheckoutContext(LIVE_TOKEN);
        Test.stopTest();

        System.assertEquals(GEORGIA_FONT_STACK, context.theme.get('font'), 'Georgia resolves to an installed serif stack.');
    }

    @isTest
    static void getCheckoutContextDiscardsAColourThatIsNotAHexLiteral() {
        Scenario s = scenario(false, true);
        // The LWC writes these values straight into inline style. Anything that is not a bare hex
        // literal is a CSS injection vector and must never leave the controller.
        update new Site_Configuration__c(Id = s.configuration.Id, Primary_Color__c = 'red;}', Accent_Color__c = 'url(x)');

        Test.startTest();
        PayForceCheckoutController.CheckoutContext context = PayForceCheckoutController.getCheckoutContext(LIVE_TOKEN);
        Test.stopTest();

        System.assertEquals(INVERTED_CARD, context.theme.get('card'), 'A malformed card colour falls back to the Inverted default.');
        System.assertEquals(INVERTED_ACCENT, context.theme.get('accent'), 'A malformed accent falls back to the Inverted default.');
        System.assert(!context.theme.get('card').contains(';'), 'No theme value may carry a CSS statement separator.');
    }

    // ================================================================ getCheckoutContext - rejections

    @isTest
    static void getCheckoutContextRejectsABlankToken() {
        scenario(false, true);

        Test.startTest();
        PayForceCheckoutController.CheckoutContext nullToken = PayForceCheckoutController.getCheckoutContext(null);
        PayForceCheckoutController.CheckoutContext emptyToken = PayForceCheckoutController.getCheckoutContext('   ');
        Test.stopTest();

        System.assertEquals(false, nullToken.valid, 'A null token cannot open a checkout.');
        System.assertEquals(INVALID_LINK_MESSAGE, nullToken.invalidReason, 'A null token reports the generic rejection.');
        System.assertEquals(false, emptyToken.valid, 'A whitespace token cannot open a checkout.');
        System.assertEquals(INVALID_LINK_MESSAGE, emptyToken.invalidReason, 'A whitespace token reports the generic rejection.');
        System.assertEquals(null, nullToken.amount, 'A rejected context discloses no amount.');
        System.assertEquals(null, nullToken.merchantName, 'A rejected context discloses no merchant name.');
        System.assertEquals(8, nullToken.theme.size(), 'A rejected context still carries the theme so the page stays on brand.');
        System.assertNotEquals(
            nullToken.theme.get('card'),
            nullToken.theme.get('ink'),
            'Even the rejection panel needs readable text on its card.'
        );
    }

    @isTest
    static void getCheckoutContextRejectsAnUnknownToken() {
        scenario(false, true);

        Test.startTest();
        PayForceCheckoutController.CheckoutContext context = PayForceCheckoutController.getCheckoutContext(UNKNOWN_TOKEN);
        Test.stopTest();

        System.assertEquals(false, context.valid, 'A token that matches no Payment_Link__c is not valid.');
        System.assertEquals(INVALID_LINK_MESSAGE, context.invalidReason, 'An unknown token reports the generic rejection.');
        System.assertEquals(null, context.invoiceReference, 'An unknown token discloses no invoice reference.');
        System.assertEquals(null, context.amount, 'An unknown token discloses no amount.');
    }

    @isTest
    static void getCheckoutContextRejectsAnInactiveLink() {
        Scenario s = scenario(false, true);
        update new Payment_Link__c(Id = s.link.Id, Status__c = 'Voided');

        Test.startTest();
        PayForceCheckoutController.CheckoutContext context = PayForceCheckoutController.getCheckoutContext(LIVE_TOKEN);
        Test.stopTest();

        System.assertEquals(false, context.valid, 'A voided link is not valid.');
        System.assertEquals(INACTIVE_LINK_MESSAGE, context.invalidReason, 'A non-Active status reports the inactive wording.');
        System.assertEquals(null, context.amount, 'A rejected link discloses no amount.');
    }

    @isTest
    static void getCheckoutContextRejectsAnExpiredLink() {
        Scenario s = scenario(false, true);
        update new Payment_Link__c(Id = s.link.Id, Expiry_Date__c = System.now().addDays(-1));

        Test.startTest();
        PayForceCheckoutController.CheckoutContext context = PayForceCheckoutController.getCheckoutContext(LIVE_TOKEN);
        Test.stopTest();

        System.assertEquals(false, context.valid, 'A link whose expiry has passed is not valid.');
        System.assertEquals(EXPIRED_LINK_MESSAGE, context.invalidReason, 'A past expiry reports the expired wording.');
    }

    @isTest
    static void getCheckoutContextRejectsAUsedUpLink() {
        Scenario s = scenario(false, true);
        // The factory allows one use. Spending it must close the link.
        update new Payment_Link__c(Id = s.link.Id, Use_Count__c = 1);

        Test.startTest();
        PayForceCheckoutController.CheckoutContext context = PayForceCheckoutController.getCheckoutContext(LIVE_TOKEN);
        Test.stopTest();

        System.assertEquals(false, context.valid, 'A link at its use limit is not valid.');
        System.assertEquals(USED_LINK_MESSAGE, context.invalidReason, 'A spent link reports the already-used wording.');
    }

    @isTest
    static void getCheckoutContextAcceptsALinkWithNoUseLimit() {
        Scenario s = scenario(false, true);
        Payment_Link__c unlimited = [
            SELECT Id, Max_Allowed_Uses__c, Use_Count__c
            FROM Payment_Link__c
            WHERE Id = :s.link.Id
        ];
        unlimited.Max_Allowed_Uses__c = null;
        unlimited.Use_Count__c = 25;
        update unlimited;

        Test.startTest();
        PayForceCheckoutController.CheckoutContext context = PayForceCheckoutController.getCheckoutContext(LIVE_TOKEN);
        Test.stopTest();

        System.assertEquals(true, context.valid, 'Without Max_Allowed_Uses__c the use count cannot exhaust the link.');
        System.assertEquals(null, context.invalidReason, 'An unlimited link carries no rejection reason.');
    }

    @isTest
    static void getCheckoutContextFallsBackToTheLinkNameWithoutAPaymentRequest() {
        // Payment_Request__c is an optional lookup on Payment_Link__c. A link raised without one must
        // still resolve rather than dereference a null parent.
        Scenario s = scenario(false, true);
        Payment_Link__c detached = [SELECT Id, Name, Payment_Request__c FROM Payment_Link__c WHERE Id = :s.link.Id];
        detached.Payment_Request__c = null;
        update detached;
        String linkName = detached.Name;

        Test.startTest();
        PayForceCheckoutController.CheckoutContext context = PayForceCheckoutController.getCheckoutContext(LIVE_TOKEN);
        Test.stopTest();

        System.assertEquals(true, context.valid, 'A link with no payment request is still a valid link.');
        System.assertEquals(linkName, context.invoiceReference, 'The link auto number is the invoice reference fallback.');
        System.assertEquals(null, context.amount, 'With no request behind it the link carries no amount.');
        System.assertEquals(null, context.dueDate, 'With no request behind it the link carries no due date.');
    }

    // ================================================================ authorizePayment - success

    @isTest
    static void authorizePaymentRecordsAnAuthorizedPayment() {
        Scenario s = scenario(true, true);
        PayForceGatewayMock mock = installMock(200, APPROVED_BODY);

        Test.startTest();
        PayForceGatewayService.AuthResult result = PayForceCheckoutController.authorizePayment(
            LIVE_TOKEN,
            PAYMENT_METHOD_TOKEN
        );
        Test.stopTest();

        System.assertEquals(true, result.success, 'An approved gateway response is a successful authorisation.');
        System.assertEquals(TRANSACTION_TOKEN, result.transactionToken, 'The gateway transaction token must be returned.');
        System.assertEquals(1, mock.callCount, 'Exactly one gateway callout is made per authorisation.');

        List<Payment__c> payments = allPayments();
        System.assertEquals(1, payments.size(), 'One Payment__c is written per authorisation.');
        Payment__c payment = payments[0];
        System.assertEquals('Authorized', payment.Status__c, 'A successful authorisation is recorded as Authorized.');
        System.assertEquals('Manual', payment.Capture_Type__c, 'The checkout authorises and holds, so capture is Manual.');
        System.assertEquals(TRANSACTION_TOKEN, payment.Gateway_Transaction_Token__c, 'The opaque transaction token is stored.');
        System.assertEquals(AMOUNT, payment.Amount__c.setScale(2), 'The payment carries the requested amount.');
        System.assertEquals(s.merchant.Id, payment.Merchant__c, 'The payment is stamped with the merchant.');
        System.assertEquals(s.gateway.Id, payment.Gateway_Connection__c, 'The payment records which connection took it.');
        System.assertEquals('Payment Link', payment.Initiation_Channel__c, 'The initiation channel is Payment Link.');
        System.assertEquals('Credit Card', payment.Payment_Method_Type__c, 'The payment method type is Credit Card.');
        System.assertEquals(null, payment.Gateway_Response_Code__c, 'A success writes no failure code.');
        System.assertEquals(null, payment.Gateway_Error_Message__c, 'A success writes no error message.');

        Payment_Link__c link = reloadLink(s.link.Id);
        System.assertEquals(1, link.Use_Count__c.intValue(), 'A successful authorisation spends one use of the link.');

        Payment_Request__c request = reloadRequest(s.request.Id);
        System.assertEquals('Paid', request.Status__c, 'The Payment_Request__c moves to Paid.');
        System.assertEquals(payment.Id, request.Payment__c, 'The request points at the payment that settled it.');
    }

    @isTest
    static void authorizePaymentCarriesTheSourceRecordFromTheRequestOntoThePayment() {
        Scenario s = scenario(true, true);
        Account a = new Account(Name = 'Source Record Co');
        insert a;
        update new Payment_Request__c(Id = s.request.Id, Related_Record_Id__c = String.valueOf(a.Id));
        installMock(200, APPROVED_BODY);

        Test.startTest();
        PayForceCheckoutController.authorizePayment(LIVE_TOKEN, PAYMENT_METHOD_TOKEN);
        Test.stopTest();

        List<Payment__c> payments = [SELECT Id, Related_Record_Id__c FROM Payment__c];
        System.assertEquals(1, payments.size(), 'One Payment__c is written per authorisation.');
        // Without this the record page that raised the link can be paid and still have nothing to
        // show for it: the payment exists but points at no record.
        System.assertEquals(
            String.valueOf(a.Id),
            payments[0].Related_Record_Id__c,
            'The payment must point back at the record the link was raised from.'
        );
    }

    @isTest
    static void authorizePaymentWritesAnAuditTrailWithoutTheInstrumentToken() {
        scenario(true, true);
        installMock(200, APPROVED_BODY);

        Test.startTest();
        PayForceCheckoutController.authorizePayment(LIVE_TOKEN, PAYMENT_METHOD_TOKEN);
        Test.stopTest();

        List<Audit_Log__c> entries = [
            SELECT Id, Event_Type__c, Affected_Object__c, Affected_Record__c, Detail__c
            FROM Audit_Log__c
            WHERE Event_Type__c = 'Payment Processed'
        ];
        System.assertEquals(1, entries.size(), 'One audit row is written for the processed payment.');
        System.assertEquals('Payment__c', entries[0].Affected_Object__c, 'The audit row names the Payment__c object.');
        System.assert(
            entries[0].Detail__c.contains(TRANSACTION_TOKEN),
            'The audit detail records the opaque gateway transaction token.'
        );
        System.assert(
            !entries[0].Detail__c.contains(PAYMENT_METHOD_TOKEN),
            'The payment method token must never reach the audit trail.'
        );
    }

    @isTest
    static void authorizePaymentNeverTransmitsAnythingPanShaped() {
        scenario(true, true);
        PayForceGatewayMock mock = installMock(200, APPROVED_BODY);

        Test.startTest();
        PayForceCheckoutController.authorizePayment(LIVE_TOKEN, PAYMENT_METHOD_TOKEN);
        Test.stopTest();

        String body = mock.lastRequestBody();
        System.assert(body.contains(PAYMENT_METHOD_TOKEN), 'Only the opaque payment method token identifies the instrument.');
        System.assertEquals(
            false,
            PAN_SHAPED_DIGIT_RUN.matcher(body).find(),
            'No PAN-shaped digit run may ever reach the request body.'
        );
        System.assertEquals(
            true,
            mock.lastRequest.getEndpoint().startsWith('callout:'),
            'Every gateway request addresses a Named Credential, never a literal host with an inline key.'
        );
        System.assertEquals(
            null,
            mock.lastRequest.getHeader('Authorization'),
            'Apex never sets an Authorization header - the Named Credential supplies the credential.'
        );
    }

    // ================================================================ authorizePayment - failure

    @isTest
    static void authorizePaymentRecordsAFailedPaymentWithTheGatewayResponseCode() {
        Scenario s = scenario(true, true);
        installMock(402, HTTP_ERROR_BODY);

        Test.startTest();
        PayForceGatewayService.AuthResult result = PayForceCheckoutController.authorizePayment(
            LIVE_TOKEN,
            PAYMENT_METHOD_TOKEN
        );
        Test.stopTest();

        System.assertEquals(false, result.success, 'A non-2xx gateway response is a failed authorisation.');
        System.assertEquals('402', result.responseCode, 'The HTTP status becomes the response code on a non-2xx.');

        List<Payment__c> payments = allPayments();
        System.assertEquals(1, payments.size(), 'A gateway failure is still recorded as one Payment__c.');
        Payment__c payment = payments[0];
        System.assertEquals('Failed', payment.Status__c, 'A declined authorisation is recorded as Failed.');
        System.assertEquals('402', payment.Gateway_Response_Code__c, 'The gateway response code is stored on the payment.');
        System.assert(
            payment.Gateway_Error_Message__c.contains('Insufficient funds.'),
            'The gateway error message is stored on the payment.'
        );
        System.assertEquals(null, payment.Gateway_Transaction_Token__c, 'A failed authorisation holds no transaction token.');
        System.assertEquals(s.gateway.Id, payment.Gateway_Connection__c, 'The failed payment still records the connection.');

        Payment_Link__c link = reloadLink(s.link.Id);
        System.assertEquals(0, link.Use_Count__c.intValue(), 'A failed authorisation does not spend a use of the link.');

        Payment_Request__c request = reloadRequest(s.request.Id);
        System.assertEquals('Sent', request.Status__c, 'A failed authorisation leaves the request unpaid.');
    }

    @isTest
    static void authorizePaymentRecordsTheDeclineCodeFromATwoHundredDecline() {
        Scenario s = scenario(true, true);
        installMock(200, DECLINE_BODY);

        Test.startTest();
        PayForceGatewayService.AuthResult result = PayForceCheckoutController.authorizePayment(
            LIVE_TOKEN,
            PAYMENT_METHOD_TOKEN
        );
        Test.stopTest();

        System.assertEquals(false, result.success, 'A 200 carrying a decline is not an authorisation.');

        List<Payment__c> payments = allPayments();
        System.assertEquals(1, payments.size(), 'A decline is recorded as one Payment__c.');
        System.assertEquals('Failed', payments[0].Status__c, 'A decline is recorded as Failed.');
        System.assertEquals(
            'card_declined',
            payments[0].Gateway_Response_Code__c,
            'The decline code from the payload is stored on the payment.'
        );
        System.assertEquals(
            0,
            reloadLink(s.link.Id).Use_Count__c.intValue(),
            'A decline does not spend a use of the link.'
        );
    }

    // ================================================================ authorizePayment - guards

    @isTest
    static void authorizePaymentRejectsAnExpiredLinkWithoutCallingTheGateway() {
        Scenario s = scenario(true, true);
        update new Payment_Link__c(Id = s.link.Id, Expiry_Date__c = System.now().addDays(-1));
        PayForceGatewayMock mock = installMock(200, APPROVED_BODY);

        Test.startTest();
        PayForceGatewayService.AuthResult result = PayForceCheckoutController.authorizePayment(
            LIVE_TOKEN,
            PAYMENT_METHOD_TOKEN
        );
        Test.stopTest();

        System.assertEquals(false, result.success, 'An expired link cannot authorise a payment.');
        System.assertEquals(EXPIRED_LINK_MESSAGE, result.errorMessage, 'The rejection carries the expired wording.');
        System.assertEquals(0, mock.callCount, 'A rejected link never reaches the gateway.');
        System.assertEquals(0, allPayments().size(), 'A rejected link writes no Payment__c.');
    }

    @isTest
    static void authorizePaymentRejectsABlankAndAnUnknownToken() {
        scenario(true, true);
        PayForceGatewayMock mock = installMock(200, APPROVED_BODY);

        Test.startTest();
        PayForceGatewayService.AuthResult blank = PayForceCheckoutController.authorizePayment(null, PAYMENT_METHOD_TOKEN);
        PayForceGatewayService.AuthResult unknown = PayForceCheckoutController.authorizePayment(
            UNKNOWN_TOKEN,
            PAYMENT_METHOD_TOKEN
        );
        Test.stopTest();

        System.assertEquals(false, blank.success, 'A blank token cannot authorise a payment.');
        System.assertEquals(INVALID_LINK_MESSAGE, blank.errorMessage, 'A blank token reports the generic rejection.');
        System.assertEquals(false, unknown.success, 'An unknown token cannot authorise a payment.');
        System.assertEquals(INVALID_LINK_MESSAGE, unknown.errorMessage, 'An unknown token reports the generic rejection.');
        System.assertEquals(0, mock.callCount, 'Neither rejection reaches the gateway.');
        System.assertEquals(0, allPayments().size(), 'Neither rejection writes a Payment__c.');
    }

    @isTest
    static void authorizePaymentReportsAMerchantWithNoActiveGateway() {
        scenario(false, true);
        PayForceGatewayMock mock = installMock(200, APPROVED_BODY);

        Test.startTest();
        PayForceGatewayService.AuthResult result = PayForceCheckoutController.authorizePayment(
            LIVE_TOKEN,
            PAYMENT_METHOD_TOKEN
        );
        Test.stopTest();

        System.assertEquals(false, result.success, 'Without an active connection there is no authorisation.');
        System.assertEquals(NO_ACTIVE_GATEWAY_MESSAGE, result.errorMessage, 'The gateway exception message is surfaced verbatim.');
        System.assertEquals(0, mock.callCount, 'No callout is attempted without a resolvable connection.');
        System.assertEquals(0, allPayments().size(), 'Nothing was charged, so no Payment__c is written.');
    }

    @isTest
    static void authorizePaymentRejectsABlankPaymentMethodToken() {
        scenario(true, true);
        PayForceGatewayMock mock = installMock(200, APPROVED_BODY);

        Test.startTest();
        PayForceGatewayService.AuthResult result = PayForceCheckoutController.authorizePayment(LIVE_TOKEN, '  ');
        Test.stopTest();

        System.assertEquals(false, result.success, 'There is no authorisation without an instrument token.');
        System.assert(String.isNotBlank(result.errorMessage), 'The caller is told why the attempt was refused.');
        System.assertEquals(0, mock.callCount, 'No callout is attempted without an instrument token.');
        System.assertEquals(0, allPayments().size(), 'A refused attempt writes no Payment__c.');
    }

    // ------------------------------------------------------------------ the instalment plan

    /**
     * The breakdown the payer sees, read straight off the stored figures. The final instalment and
     * the interest are the two the controller derives - see applyEmiPlan - so they are what these
     * assertions are really about.
     */
    @IsTest
    static void anEmiLinkReportsTheStoredPlanToTheCheckout() {
        Scenario s = scenario(true, true);
        update new Payment_Request__c(
            Id = s.request.Id,
            Amount__c = 215489.08,
            Payment_Type__c = 'EMI',
            EMI_Principal_Amount__c = 200000,
            EMI_Months__c = 12,
            EMI_Interest_Rate__c = 14,
            EMI_Monthly_Amount__c = 17957.42,
            EMI_Total_Payable__c = 215489.08,
            EMI_No_Cost__c = false
        );

        Test.startTest();
        PayForceCheckoutController.CheckoutContext context =
            PayForceCheckoutController.getCheckoutContext(LIVE_TOKEN);
        Test.stopTest();

        Assert.isTrue(context.valid);
        Assert.areEqual(12, context.emiMonths);
        Assert.areEqual(17957.42, context.emiMonthlyAmount);
        Assert.areEqual(215489.08, context.emiTotalPayable);
        Assert.areEqual(14, context.emiInterestRate);
        Assert.isFalse(context.emiNoCost);
        Assert.areEqual(17957.46, context.emiFinalAmount,
            'Eleven instalments at the monthly figure, and the rounding drift owed in the twelfth.');
        Assert.areEqual(15489.08, context.emiTotalInterest, 'The total payable less the principal it was quoted on.');
        Assert.areEqual(200000.00, context.emiPrincipal, 'What was asked for before interest.');
        Assert.areEqual(215489.08, context.amount, 'And what the payer is actually charged, in one payment.');
    }

    @IsTest
    static void aNoCostEmiLinkReportsNoInterest() {
        Scenario s = scenario(true, true);
        update new Payment_Request__c(
            Id = s.request.Id,
            Amount__c = 1200,
            Payment_Type__c = 'EMI',
            EMI_Principal_Amount__c = 1200,
            EMI_Months__c = 6,
            EMI_Interest_Rate__c = 0,
            EMI_Monthly_Amount__c = 200,
            EMI_Total_Payable__c = 1200,
            EMI_No_Cost__c = true
        );

        Test.startTest();
        PayForceCheckoutController.CheckoutContext context =
            PayForceCheckoutController.getCheckoutContext(LIVE_TOKEN);
        Test.stopTest();

        Assert.isTrue(context.emiNoCost);
        Assert.areEqual(0, context.emiTotalInterest);
        Assert.areEqual(context.amount, context.emiPrincipal, 'No interest, so nothing was added to what was asked for.');
        Assert.areEqual(200.00, context.emiFinalAmount, 'An even split leaves no drift for the last month to carry.');
    }

    /** Every link raised before EMI existed, and every one generateLink raises since. */
    @IsTest
    static void anOrdinaryLinkReportsNoPlanAndTheCheckoutShowsNone() {
        scenario(true, true);

        Test.startTest();
        PayForceCheckoutController.CheckoutContext context =
            PayForceCheckoutController.getCheckoutContext(LIVE_TOKEN);
        Test.stopTest();

        Assert.isTrue(context.valid, 'Unchanged in every other respect.');
        Assert.isNull(context.emiMonths, 'Null months is the flag the checkout tests - no breakdown is rendered.');
        Assert.isNull(context.emiTotalPayable);
        Assert.isNull(context.emiPrincipal);
        Assert.isFalse(context.emiNoCost);
    }

    // ------------------------------------------------------------------ pickable instalments

    /** Everything the checkout needs to list the instalments and let the payer tick them. */
    @IsTest
    static void anEmiLinkReportsEveryInstalmentAndWhatIsStillOwed() {
        Scenario s = scenario(true, true);
        update new Payment_Request__c(
            Id = s.request.Id,
            Amount__c = 1200,
            Payment_Type__c = 'EMI',
            EMI_Principal_Amount__c = 1200,
            EMI_Months__c = 6,
            EMI_Interest_Rate__c = 0,
            EMI_Monthly_Amount__c = 200,
            EMI_Total_Payable__c = 1200,
            EMI_No_Cost__c = true
        );

        Test.startTest();
        PayForceCheckoutController.CheckoutContext context =
            PayForceCheckoutController.getCheckoutContext(LIVE_TOKEN);
        Test.stopTest();

        Assert.areEqual(6, context.emiInstalments.size());
        Assert.areEqual(1, context.emiInstalments[0].instalmentNumber);
        Assert.areEqual(200.00, context.emiInstalments[0].amount);
        Assert.isFalse(context.emiInstalments[0].paid);
        Assert.areEqual(1200.00, context.emiAmountDue, 'Nothing settled yet, so the whole plan is owed.');
    }

    /** A settled instalment stops being owed, and stops being offered. */
    @IsTest
    static void aSettledInstalmentIsReportedPaidAndDroppedFromWhatIsDue() {
        Scenario s = scenario(true, true);
        update new Payment_Request__c(
            Id = s.request.Id,
            Amount__c = 1200,
            Payment_Type__c = 'EMI',
            EMI_Principal_Amount__c = 1200,
            EMI_Months__c = 6,
            EMI_Monthly_Amount__c = 200,
            EMI_Total_Payable__c = 1200,
            EMI_No_Cost__c = true,
            EMI_Instalments_Paid__c = '2,4'
        );

        Test.startTest();
        PayForceCheckoutController.CheckoutContext context =
            PayForceCheckoutController.getCheckoutContext(LIVE_TOKEN);
        Test.stopTest();

        Assert.isTrue(context.emiInstalments[1].paid, 'Instalment 2 is settled.');
        Assert.isTrue(context.emiInstalments[3].paid, 'Instalment 4 is settled.');
        Assert.isFalse(context.emiInstalments[0].paid);
        Assert.areEqual(800.00, context.emiAmountDue, 'Four of six still owed, at 200 each.');
    }

    /** An ordinary link has no instalments to list, and must not grow any. */
    @IsTest
    static void anOrdinaryLinkListsNoInstalments() {
        scenario(true, true);

        Test.startTest();
        PayForceCheckoutController.CheckoutContext context =
            PayForceCheckoutController.getCheckoutContext(LIVE_TOKEN);
        Test.stopTest();

        Assert.areEqual(0, context.emiInstalments.size());
        Assert.isNull(context.emiAmountDue);
    }

    // ------------------------------------------------------------------ dual capture mode

    /** Routes by endpoint: the intent creation POST and the capture POST are different calls. */
    private class DualModeMock implements HttpCalloutMock {
        String intentBody;
        Integer captureStatus;
        String captureBody;
        Integer captureCalls = 0;

        DualModeMock(String intentBody, Integer captureStatus, String captureBody) {
            this.intentBody = intentBody;
            this.captureStatus = captureStatus;
            this.captureBody = captureBody;
        }

        public HttpResponse respond(HttpRequest request) {
            HttpResponse response = new HttpResponse();
            response.setHeader('Content-Type', 'application/json');
            if (request.getEndpoint().contains('/capture')) {
                captureCalls++;
                response.setStatusCode(captureStatus);
                response.setBody(captureBody);
            } else {
                response.setStatusCode(200);
                response.setBody(intentBody);
            }
            return response;
        }
    }

    @isTest
    static void authorizePaymentCapturesAutomaticallyWhenStripeAllowsIt() {
        Scenario s = scenario(false, true);
        s.gateway = PayForceTestDataFactory.gateway(s.merchant, true, 'Stripe');
        DualModeMock mock = new DualModeMock(
            '{"id":"' + TRANSACTION_TOKEN + '","status":"requires_capture"}', 200,
            '{"id":"' + TRANSACTION_TOKEN + '","status":"succeeded"}'
        );
        Test.setMock(HttpCalloutMock.class, mock);

        Test.startTest();
        PayForceGatewayService.AuthResult result = PayForceCheckoutController.authorizePayment(
            LIVE_TOKEN,
            PAYMENT_METHOD_TOKEN
        );
        Test.stopTest();

        Assert.areEqual(1, mock.captureCalls, 'A held intent is captured automatically, exactly once.');
        List<Payment__c> payments = allPayments();
        Assert.areEqual('Captured', payments[0].Status__c, 'Automatic capture took the money.');
        Assert.areEqual('Auto', payments[0].Capture_Type__c, 'Nobody pressed Capture for this one.');
    }

    @isTest
    static void authorizePaymentFallsBackToManualCaptureWhenStripeDeclinesIt() {
        Scenario s = scenario(false, true);
        s.gateway = PayForceTestDataFactory.gateway(s.merchant, true, 'Stripe');
        DualModeMock mock = new DualModeMock(
            '{"id":"' + TRANSACTION_TOKEN + '","status":"requires_capture"}', 402,
            '{"error":{"code":"card_declined","message":"The card was declined on capture."}}'
        );
        Test.setMock(HttpCalloutMock.class, mock);

        Test.startTest();
        PayForceGatewayService.AuthResult result = PayForceCheckoutController.authorizePayment(
            LIVE_TOKEN,
            PAYMENT_METHOD_TOKEN
        );
        Test.stopTest();

        Assert.areEqual(1, mock.captureCalls, 'Automatic capture is still attempted.');
        List<Payment__c> payments = allPayments();
        Assert.areEqual('Authorized', payments[0].Status__c,
            'The authorisation stands - the card was never declined, only the automatic capture was.');
        Assert.areEqual('Manual', payments[0].Capture_Type__c,
            'Automatic capture failed, so this one waits for the Capture button.');
        Assert.areEqual('AUTO_CAPTURE_FAILED', payments[0].Gateway_Response_Code__c,
            'An operator opening this payment must see why it still needs a hand.');
        Assert.isTrue(payments[0].Gateway_Error_Message__c.contains('card_declined'),
            'Stripe\'s own reason is kept, not replaced with something generic.');
    }

    // ================================================================ authorizeBankPayment (eCheck)

    private static final String AUTHNET_APPROVED_BODY =
        '{"transactionResponse":{"responseCode":"1","transId":"80060000123",' +
        '"messages":[{"code":"1","description":"This transaction has been approved."}]},' +
        '"messages":{"resultCode":"Ok","message":[{"code":"I00001","text":"Successful."}]}}';
    private static final String AUTHNET_DECLINED_BODY =
        '{"transactionResponse":{"responseCode":"2","transId":"0",' +
        '"errors":[{"errorCode":"2","errorText":"This transaction has been declined."}]},' +
        '"messages":{"resultCode":"Error","message":[{"code":"E00027","text":"The transaction was unsuccessful."}]}}';

    /** A scenario whose merchant is on Authorize.Net with credentials saved. */
    private static Scenario bankScenario() {
        Scenario s = scenario(false, true);
        Gateway_Connection__c g = PayForceTestDataFactory.gateway(s.merchant, true, 'Authorize.Net');
        g.Authorize_Net_Api_Login_Id__c = 'testLoginId';
        g.Authorize_Net_Transaction_Key__c = 'testTransactionKey';
        update g;
        s.gateway = g;
        return s;
    }

    @isTest
    static void authorizeBankPaymentRecordsAPendingBankPaymentAndSpendsTheLink() {
        Scenario s = bankScenario();
        PayForceGatewayMock mock = installMock(200, AUTHNET_APPROVED_BODY);

        Test.startTest();
        PayForceGatewayService.AuthResult result =
            PayForceCheckoutController.authorizeBankPayment(LIVE_TOKEN, 'opaque_bank_token_1', 'Jane Payer', 'Test Bank');
        Test.stopTest();

        Assert.isTrue(result.success, 'An accepted debit is a success.');
        Assert.areEqual(1, mock.callCount, 'One callout: a bank debit has no capture step, so PayForceAutoCapture must not run.');

        List<Payment__c> payments = allPayments();
        Assert.areEqual(1, payments.size(), 'One Payment__c is written.');
        Assert.areEqual('Pending', payments[0].Status__c, 'Accepted for processing is not Captured: it has not settled.');
        Assert.areEqual('Auto', payments[0].Capture_Type__c, 'There is no manual capture to do.');
        Assert.areEqual('ACH', payments[0].Payment_Method_Type__c, 'The method is recorded as ACH.');
        Assert.areEqual('80060000123', payments[0].Gateway_Transaction_Token__c, 'The transaction id is stored.');
        Assert.areEqual(null, payments[0].Gateway_Error_Message__c, 'A success writes no error.');
        Assert.areEqual(result.paymentId, payments[0].Id, 'The result names the payment for the receipt.');

        Assert.areEqual(1, reloadLink(s.link.Id).Use_Count__c.intValue(), 'The link is spent: the debit was submitted.');
        Assert.areEqual('Paid', reloadRequest(s.request.Id).Status__c, 'The request moves to Paid.');
    }

    @isTest
    static void authorizeBankPaymentRecordsADeclineAsFailedAndLeavesTheLinkLive() {
        Scenario s = bankScenario();
        installMock(200, AUTHNET_DECLINED_BODY);

        Test.startTest();
        PayForceGatewayService.AuthResult result =
            PayForceCheckoutController.authorizeBankPayment(LIVE_TOKEN, 'opaque_bank_token_1', 'Jane Payer', null);
        Test.stopTest();

        Assert.isFalse(result.success, 'A declined debit is not a success.');
        List<Payment__c> payments = allPayments();
        Assert.areEqual(1, payments.size(), 'A decline is still recorded.');
        Assert.areEqual('Failed', payments[0].Status__c, 'A declined debit is Failed.');
        Assert.areEqual('2', payments[0].Gateway_Response_Code__c, 'The gateway code is kept.');
        Assert.areEqual(0, reloadLink(s.link.Id).Use_Count__c.intValue(), 'A decline does not spend the link.');
    }

    @isTest
    static void authorizeBankPaymentRefusesAMerchantNotOnAuthorizeNetWithoutRecordingAnything() {
        scenario(true, true);
        PayForceGatewayMock mock = installMock(200, AUTHNET_APPROVED_BODY);

        Test.startTest();
        PayForceGatewayService.AuthResult result =
            PayForceCheckoutController.authorizeBankPayment(LIVE_TOKEN, 'opaque_bank_token_1', 'Jane Payer', null);
        Test.stopTest();

        Assert.isFalse(result.success, 'A merchant that cannot take bank debits gets a refusal.');
        Assert.isTrue(result.errorMessage.contains('only wired for Authorize.Net'), 'The reason is stated.');
        Assert.areEqual(0, mock.callCount, 'Nothing is sent to the gateway.');
        Assert.areEqual(0, allPayments().size(), 'No payment is recorded for a debit that was never attempted.');
    }

    @isTest
    static void authorizeBankPaymentRefusesABlankOrUnknownLink() {
        bankScenario();
        PayForceGatewayMock mock = installMock(200, AUTHNET_APPROVED_BODY);

        Test.startTest();
        PayForceGatewayService.AuthResult blank = PayForceCheckoutController.authorizeBankPayment('', 'opaque_bank_token_1', null, null);
        PayForceGatewayService.AuthResult unknown = PayForceCheckoutController.authorizeBankPayment(UNKNOWN_TOKEN, 'opaque_bank_token_1', null, null);
        Test.stopTest();

        Assert.isFalse(blank.success, 'A blank token is refused.');
        Assert.isFalse(unknown.success, 'An unknown token is refused.');
        Assert.areEqual(0, mock.callCount, 'No callout for a link that does not resolve.');
        Assert.areEqual(0, allPayments().size(), 'Nothing is recorded.');
    }
}
