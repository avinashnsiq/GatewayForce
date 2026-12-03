/**
 * PayForceCheckoutControllerGuestTest
 * -----------------------------------
 * Covers PayForceCheckoutControllerGuest end to end, and is maintained alongside it rather than
 * alongside PayForceCheckoutControllerTest - the two audiences are separate implementations and
 * their tests move independently.
 *
 * THE TESTS THAT MATTER MOST
 *   The audience gate. This controller is reachable by an unauthenticated Guest User, so the one
 *   property worth proving over and over is that a Community link cannot be resolved, cannot be
 *   sent to Stripe and cannot be confirmed through it - and that the refusal gives away nothing
 *   about whether the token was real. Four tests hold that line, one per entry point plus the
 *   wording. If any of them ever goes green by accident, the Community login is bypassable.
 *
 * THE REST
 *   getCheckoutContext: a live guest link, and each of the five rejection branches with its exact
 *   user-facing wording - a blank token, an unknown token, an inactive link, an expired link and a
 *   link whose uses are spent. Plus theme resolution: the merchant's Site_Configuration__c, the
 *   Inverted fallback when there is no configuration, font-family resolution, and the hex guard
 *   that stops a malformed colour reaching the LWC's inline style.
 *
 *   startCheckout: the success path returning a Stripe URL, a rejected link that never reaches the
 *   wire, a merchant with no active gateway, and a link with no amount.
 *
 *   confirmCheckout: the success path writing an Authorized Payment__c and spending the link, a
 *   session that names a different link, a session Stripe does not recognise, and the instalment
 *   reconciliation that refuses to mark anything settled when the charge does not match the claim.
 *
 * All records come from PayForceTestDataFactory. Every callout test installs PayForceGatewayMock.
 * Every test method asserts.
 */
@isTest
private class PayForceCheckoutControllerGuestTest {
    // ---------------------------------------------------------------- exact contract wording

    private static final String INVALID_LINK_MESSAGE = 'This payment link is not valid.';
    private static final String INACTIVE_LINK_MESSAGE = 'This payment link is no longer active.';
    private static final String EXPIRED_LINK_MESSAGE = 'This payment link has expired.';
    private static final String USED_LINK_MESSAGE = 'This payment link has already been used.';
    private static final String NO_AMOUNT_MESSAGE = 'This link has no amount to charge.';

    // ---------------------------------------------------------------- the Inverted theme

    private static final String INVERTED_GROUND = '#F7F8F0';
    private static final String INVERTED_CARD = '#355872';
    private static final String INVERTED_ACCENT = '#9CD5FF';
    private static final String INVERTED_MUTED = '#7AAACE';
    private static final String SYSTEM_FONT_STACK = '-apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, Helvetica, Arial, sans-serif';
    private static final String GEORGIA_FONT_STACK = 'Georgia, "Times New Roman", serif';

    // ---------------------------------------------------------------- fixtures

    private static final Decimal AMOUNT = 249.99;
    private static final String LIVE_TOKEN = 'pf_guest_token_live_4c1d90ab';
    private static final String UNKNOWN_TOKEN = 'pf_guest_token_that_was_never_minted';

    /** Opaque test identifiers. Nothing here is, or resembles, a real instrument. */
    private static final String SESSION_ID = 'cs_test_opaque_7b3e51cd';
    private static final String PAYMENT_INTENT_ID = 'pi_opaque_test_2f9a64de';
    private static final String CHECKOUT_URL = 'https://checkout.stripe.com/c/pay/cs_test_opaque_7b3e51cd';

    private static final String CREATED_SESSION_BODY =
        '{"id":"' + SESSION_ID + '","url":"' + CHECKOUT_URL + '"}';

    /**
     * A finished manual-capture session. payment_status is 'unpaid' with a payment_intent, which is
     * Stripe's honest answer for an authorised hold - see PayForceStripeAdapter.retrieveCheckoutSession.
     * amount_total is in minor units, so 24999 is the 249.99 this link is for.
     */
    private static String retrievedSessionBody(String clientReference, Integer minorUnits) {
        return '{"payment_status":"unpaid"' +
            ',"client_reference_id":"' + clientReference + '"' +
            ',"payment_intent":"' + PAYMENT_INTENT_ID + '"' +
            ',"amount_total":' + minorUnits +
            ',"currency":"usd"}';
    }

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
        // The factory stamps Recipient_User_Type__c = 'Guest', which is this controller's audience.
        s.link = PayForceTestDataFactory.link(s.request, LIVE_TOKEN);
        return s;
    }

    /** The same scenario, but with the link moved to the audience this controller must refuse. */
    private static Scenario communityScenario(Boolean withActiveGateway) {
        Scenario s = scenario(withActiveGateway, true);
        s.link.Recipient_User_Type__c = 'Community';
        update s.link;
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
                Payment_Type__c,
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
        return [
            SELECT Id, Status__c, Payment__c, EMI_Instalments_Paid__c
            FROM Payment_Request__c
            WHERE Id = :requestId
        ];
    }

    // ================================================================ THE AUDIENCE GATE
    //
    // The security boundary between the guest flow and the Community one. Every entry point applies
    // it, so every entry point is tested for it.

    @isTest
    static void getCheckoutContextRefusesALinkRaisedForACommunityPayer() {
        communityScenario(false);

        Test.startTest();
        PayForceCheckoutControllerGuest.GuestCheckoutContext context =
            PayForceCheckoutControllerGuest.getCheckoutContext(LIVE_TOKEN);
        Test.stopTest();

        System.assertEquals(
            false,
            context.valid,
            'A Community link must never resolve through the guest controller - that is the login bypass this gate exists to prevent.'
        );
        System.assertEquals(
            INVALID_LINK_MESSAGE,
            context.invalidReason,
            'The refusal must use the same wording a bad token gets. Naming the real cause would confirm to an anonymous caller that the token is live.'
        );
    }

    @isTest
    static void aRefusedCommunityLinkDisclosesNoOrderDetail() {
        communityScenario(false);

        Test.startTest();
        PayForceCheckoutControllerGuest.GuestCheckoutContext context =
            PayForceCheckoutControllerGuest.getCheckoutContext(LIVE_TOKEN);
        Test.stopTest();

        System.assertEquals(null, context.merchantName, 'A refused link must disclose no merchant name.');
        System.assertEquals(null, context.amount, 'A refused link must disclose no amount.');
        System.assertEquals(null, context.invoiceReference, 'A refused link must disclose no invoice reference.');
        System.assertEquals(null, context.dueDate, 'A refused link must disclose no due date.');
        System.assertNotEquals(null, context.theme, 'The theme still travels, so the refusal renders on brand.');
    }

    @isTest
    static void startCheckoutRefusesACommunityLinkWithoutCallingStripe() {
        Scenario s = communityScenario(true);
        PayForceGatewayMock mock = installMock(200, CREATED_SESSION_BODY);

        Test.startTest();
        PayForceStripeAdapter.SessionResult result =
            PayForceCheckoutControllerGuest.startCheckout(LIVE_TOKEN, 'https://example.invalid/guest-checkout', null);
        Test.stopTest();

        System.assertEquals(false, result.success, 'A Community link must not open a guest Stripe session.');
        System.assertEquals(INVALID_LINK_MESSAGE, result.errorMessage, 'The refusal must not name its real cause.');
        System.assertEquals(0, mock.callCount, 'A refused link must never reach the wire.');
        System.assertEquals(0, allPayments().size(), 'A refused link must write no payment.');
        System.assertEquals(0, reloadLink(s.link.Id).Use_Count__c, 'A refused link must not be spent.');
    }

    @isTest
    static void confirmCheckoutRefusesACommunityLinkAndRecordsNothing() {
        Scenario s = communityScenario(true);
        PayForceGatewayMock mock = installMock(200, retrievedSessionBody(LIVE_TOKEN, 24999));

        Test.startTest();
        PayForceGatewayService.AuthResult result =
            PayForceCheckoutControllerGuest.confirmCheckout(LIVE_TOKEN, SESSION_ID, null);
        Test.stopTest();

        System.assertEquals(false, result.success, 'A Community payment must never be confirmed through the guest controller.');
        System.assertEquals(INVALID_LINK_MESSAGE, result.errorMessage, 'The refusal must not name its real cause.');
        System.assertEquals(0, mock.callCount, 'The gate runs before the callout, so Stripe is never asked.');
        System.assertEquals(0, allPayments().size(), 'A refused link must write no payment.');
        System.assertEquals(0, reloadLink(s.link.Id).Use_Count__c, 'A refused link must not be spent.');
    }

    @isTest
    static void aLinkWithNoRecipientUserTypeIsTreatedAsGuest() {
        Scenario s = scenario(false, true);
        s.link.Recipient_User_Type__c = null;
        update s.link;

        Test.startTest();
        PayForceCheckoutControllerGuest.GuestCheckoutContext context =
            PayForceCheckoutControllerGuest.getCheckoutContext(LIVE_TOKEN);
        Test.stopTest();

        System.assertEquals(
            true,
            context.valid,
            'The field is how a merchant opts a link INTO the Community login, not out of it, so an empty one is a guest link.'
        );
    }

    // ================================================================ getCheckoutContext - valid

    @isTest
    static void getCheckoutContextReturnsAValidContextForALiveGuestLink() {
        Scenario s = scenario(false, true);

        Test.startTest();
        PayForceCheckoutControllerGuest.GuestCheckoutContext context =
            PayForceCheckoutControllerGuest.getCheckoutContext(LIVE_TOKEN);
        Test.stopTest();

        System.assertEquals(true, context.valid, 'A live, unexpired, unused guest link must resolve as valid.');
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

    // ================================================================ getCheckoutContext - branding
    //
    // The guest page must look exactly like the Community one, so the theme it is handed is asserted
    // against the same Site_Configuration__c values and the same Inverted fallbacks.

    @isTest
    static void getCheckoutContextBuildsTheThemeFromTheMerchantSiteConfiguration() {
        scenario(false, true);

        Test.startTest();
        PayForceCheckoutControllerGuest.GuestCheckoutContext context =
            PayForceCheckoutControllerGuest.getCheckoutContext(LIVE_TOKEN);
        Test.stopTest();

        System.assertEquals(INVERTED_GROUND, context.theme.get('ground'), 'ground must come from Background_Color__c.');
        System.assertEquals(INVERTED_CARD, context.theme.get('card'), 'card must come from Primary_Color__c.');
        System.assertEquals(INVERTED_ACCENT, context.theme.get('accent'), 'accent must come from Accent_Color__c.');
        System.assertEquals(INVERTED_MUTED, context.theme.get('muted'), 'muted must come from Muted_Color__c.');
        System.assertEquals(SYSTEM_FONT_STACK, context.theme.get('font'), 'Inter resolves to the system stack under the Experience Cloud CSP.');
        System.assertNotEquals(null, context.theme.get('ink'), 'ink is derived from the card colour and must always be present.');
        System.assertNotEquals(null, context.theme.get('btnInk'), 'btnInk is derived from the accent colour and must always be present.');
    }

    @isTest
    static void getCheckoutContextFallsBackToTheInvertedThemeWithoutASiteConfiguration() {
        scenario(false, false);

        Test.startTest();
        PayForceCheckoutControllerGuest.GuestCheckoutContext context =
            PayForceCheckoutControllerGuest.getCheckoutContext(LIVE_TOKEN);
        Test.stopTest();

        System.assertEquals(INVERTED_GROUND, context.theme.get('ground'), 'A merchant with no configuration gets the Inverted ground.');
        System.assertEquals(INVERTED_CARD, context.theme.get('card'), 'A merchant with no configuration gets the Inverted card.');
        System.assertEquals(INVERTED_ACCENT, context.theme.get('accent'), 'A merchant with no configuration gets the Inverted accent.');
        System.assertEquals(SYSTEM_FONT_STACK, context.theme.get('font'), 'A merchant with no configuration gets the system font stack.');
        System.assertEquals('Single Card', context.layout, 'A merchant with no configuration gets the default layout.');
    }

    @isTest
    static void getCheckoutContextResolvesGeorgiaToASerifStack() {
        Scenario s = scenario(false, true);
        s.configuration.Font_Family__c = 'Georgia';
        update s.configuration;

        Test.startTest();
        PayForceCheckoutControllerGuest.GuestCheckoutContext context =
            PayForceCheckoutControllerGuest.getCheckoutContext(LIVE_TOKEN);
        Test.stopTest();

        System.assertEquals(GEORGIA_FONT_STACK, context.theme.get('font'), 'Georgia must resolve to its installed serif stack.');
    }

    @isTest
    static void getCheckoutContextDiscardsAColourThatIsNotAHexLiteral() {
        Scenario s = scenario(false, true);
        /*
         * The LWC writes these straight into an inline style, so anything that is not a bare hex
         * literal is a CSS injection vector. The guest page is served to anonymous visitors, which
         * is precisely why the check is asserted here as well as on the Community side.
         *
         * The values are short because these fields are Text(7) - a full injection payload will not
         * fit in one and cannot be stored. That is a second line, not the line being tested: the
         * length cap is a property of these three fields, and the controller's hex guard is what
         * has to hold for any colour reaching it. 'red;}' closes the declaration and opens a block
         * in five characters, which is all an injection actually needs.
         */
        s.configuration.Background_Color__c = 'red;}';
        s.configuration.Primary_Color__c = 'url(x)';
        s.configuration.Accent_Color__c = 'inherit';
        update s.configuration;

        Test.startTest();
        PayForceCheckoutControllerGuest.GuestCheckoutContext context =
            PayForceCheckoutControllerGuest.getCheckoutContext(LIVE_TOKEN);
        Test.stopTest();

        System.assertEquals(INVERTED_GROUND, context.theme.get('ground'), 'A colour carrying a CSS statement separator must be discarded.');
        System.assertEquals(INVERTED_CARD, context.theme.get('card'), 'A CSS function is not a hex literal and must be discarded.');
        System.assertEquals(INVERTED_ACCENT, context.theme.get('accent'), 'A CSS keyword is not a hex literal and must be discarded.');
        System.assertEquals(
            false,
            context.theme.get('ground').contains(';'),
            'No theme value may carry a CSS statement separator into the LWC inline style.'
        );
    }

    // ================================================================ getCheckoutContext - rejections

    @isTest
    static void getCheckoutContextRejectsABlankToken() {
        scenario(false, true);

        Test.startTest();
        PayForceCheckoutControllerGuest.GuestCheckoutContext nullToken =
            PayForceCheckoutControllerGuest.getCheckoutContext(null);
        PayForceCheckoutControllerGuest.GuestCheckoutContext emptyToken =
            PayForceCheckoutControllerGuest.getCheckoutContext('   ');
        Test.stopTest();

        System.assertEquals(false, nullToken.valid, 'A null token cannot resolve a checkout.');
        System.assertEquals(INVALID_LINK_MESSAGE, nullToken.invalidReason, 'A null token gets the generic rejection.');
        System.assertEquals(false, emptyToken.valid, 'A whitespace token cannot resolve a checkout.');
        System.assertEquals(INVALID_LINK_MESSAGE, emptyToken.invalidReason, 'A whitespace token gets the generic rejection.');
        System.assertEquals(null, nullToken.merchantName, 'A rejection must disclose no merchant name.');
        System.assertEquals(null, nullToken.amount, 'A rejection must disclose no amount.');
    }

    @isTest
    static void getCheckoutContextRejectsAnUnknownToken() {
        scenario(false, true);

        Test.startTest();
        PayForceCheckoutControllerGuest.GuestCheckoutContext context =
            PayForceCheckoutControllerGuest.getCheckoutContext(UNKNOWN_TOKEN);
        Test.stopTest();

        System.assertEquals(false, context.valid, 'A token that was never minted cannot resolve a checkout.');
        System.assertEquals(INVALID_LINK_MESSAGE, context.invalidReason, 'An unknown token gets the generic rejection.');
        System.assertEquals(null, context.amount, 'A rejection must disclose no amount.');
    }

    @isTest
    static void getCheckoutContextRejectsAnInactiveLink() {
        Scenario s = scenario(false, true);
        // Voided, not Revoked: Status__c is a restricted picklist of Active / Expired / Voided.
        s.link.Status__c = 'Voided';
        update s.link;

        Test.startTest();
        PayForceCheckoutControllerGuest.GuestCheckoutContext context =
            PayForceCheckoutControllerGuest.getCheckoutContext(LIVE_TOKEN);
        Test.stopTest();

        System.assertEquals(false, context.valid, 'A link that is not Active cannot be paid.');
        System.assertEquals(INACTIVE_LINK_MESSAGE, context.invalidReason, 'An inactive link reports that it is no longer active.');
    }

    @isTest
    static void getCheckoutContextRejectsAnExpiredLink() {
        Scenario s = scenario(false, true);
        s.link.Expiry_Date__c = System.now().addDays(-1);
        update s.link;

        Test.startTest();
        PayForceCheckoutControllerGuest.GuestCheckoutContext context =
            PayForceCheckoutControllerGuest.getCheckoutContext(LIVE_TOKEN);
        Test.stopTest();

        System.assertEquals(false, context.valid, 'A link past its expiry cannot be paid.');
        System.assertEquals(EXPIRED_LINK_MESSAGE, context.invalidReason, 'An expired link reports that it has expired.');
    }

    @isTest
    static void getCheckoutContextRejectsAUsedUpLink() {
        Scenario s = scenario(false, true);
        s.link.Use_Count__c = 1;
        s.link.Max_Allowed_Uses__c = 1;
        update s.link;

        Test.startTest();
        PayForceCheckoutControllerGuest.GuestCheckoutContext context =
            PayForceCheckoutControllerGuest.getCheckoutContext(LIVE_TOKEN);
        Test.stopTest();

        System.assertEquals(false, context.valid, 'A link at its use limit cannot be paid again.');
        System.assertEquals(USED_LINK_MESSAGE, context.invalidReason, 'A spent link reports that it has already been used.');
    }

    @isTest
    static void getCheckoutContextAcceptsALinkWithNoUseLimit() {
        Scenario s = scenario(false, true);
        s.link.Max_Allowed_Uses__c = null;
        s.link.Use_Count__c = 12;
        update s.link;

        Test.startTest();
        PayForceCheckoutControllerGuest.GuestCheckoutContext context =
            PayForceCheckoutControllerGuest.getCheckoutContext(LIVE_TOKEN);
        Test.stopTest();

        System.assertEquals(true, context.valid, 'With no limit set, a use count cannot exhaust the link.');
    }

    // ================================================================ startCheckout

    @isTest
    static void startCheckoutReturnsAStripeUrlForAGuestLink() {
        scenario(true, true);
        installMock(200, CREATED_SESSION_BODY);

        Test.startTest();
        PayForceStripeAdapter.SessionResult result = PayForceCheckoutControllerGuest.startCheckout(
            LIVE_TOKEN, 'https://example.invalid/guest-checkout', null
        );
        Test.stopTest();

        System.assertEquals(true, result.success, 'A live guest link with an active gateway must open a Stripe session.');
        System.assertEquals(CHECKOUT_URL, result.url, 'The payer must be handed the URL Stripe returned.');
        System.assertEquals(0, allPayments().size(), 'Opening a session records nothing - only the confirmed return does.');
    }

    @isTest
    static void startCheckoutRejectsAnExpiredLinkWithoutCallingStripe() {
        Scenario s = scenario(true, true);
        s.link.Expiry_Date__c = System.now().addDays(-1);
        update s.link;
        PayForceGatewayMock mock = installMock(200, CREATED_SESSION_BODY);

        Test.startTest();
        PayForceStripeAdapter.SessionResult result = PayForceCheckoutControllerGuest.startCheckout(
            LIVE_TOKEN, 'https://example.invalid/guest-checkout', null
        );
        Test.stopTest();

        System.assertEquals(false, result.success, 'An expired link must not open a session.');
        System.assertEquals(EXPIRED_LINK_MESSAGE, result.errorMessage, 'The rejection must carry the expiry wording.');
        System.assertEquals(0, mock.callCount, 'A rejected link must never reach the wire.');
    }

    @isTest
    static void startCheckoutRejectsABlankAndAnUnknownToken() {
        scenario(true, true);
        PayForceGatewayMock mock = installMock(200, CREATED_SESSION_BODY);

        Test.startTest();
        PayForceStripeAdapter.SessionResult blank = PayForceCheckoutControllerGuest.startCheckout(null, null, null);
        PayForceStripeAdapter.SessionResult unknown =
            PayForceCheckoutControllerGuest.startCheckout(UNKNOWN_TOKEN, null, null);
        Test.stopTest();

        System.assertEquals(false, blank.success, 'A blank token opens nothing.');
        System.assertEquals(INVALID_LINK_MESSAGE, blank.errorMessage, 'A blank token gets the generic rejection.');
        System.assertEquals(false, unknown.success, 'An unknown token opens nothing.');
        System.assertEquals(INVALID_LINK_MESSAGE, unknown.errorMessage, 'An unknown token gets the generic rejection.');
        System.assertEquals(0, mock.callCount, 'Neither rejection may reach the wire.');
    }

    @isTest
    static void startCheckoutReportsAMerchantWithNoActiveGateway() {
        scenario(false, true);
        PayForceGatewayMock mock = installMock(200, CREATED_SESSION_BODY);

        Test.startTest();
        PayForceStripeAdapter.SessionResult result = PayForceCheckoutControllerGuest.startCheckout(
            LIVE_TOKEN, 'https://example.invalid/guest-checkout', null
        );
        Test.stopTest();

        System.assertEquals(false, result.success, 'With no active gateway there is nothing to open a session against.');
        System.assertNotEquals(null, result.errorMessage, 'The gateway failure must be reported to the payer.');
        System.assertEquals(0, mock.callCount, 'No gateway means no callout.');
    }

    @isTest
    static void startCheckoutRefusesALinkWithNoAmount() {
        Scenario s = scenario(true, true);
        /*
         * The request lookup is dropped rather than its Amount__c blanked: Amount__c is a required
         * field, so a request with no amount cannot be saved and the only way a link reaches this
         * branch in production is by carrying no request at all.
         */
        s.link.Payment_Request__c = null;
        update s.link;
        PayForceGatewayMock mock = installMock(200, CREATED_SESSION_BODY);

        Test.startTest();
        PayForceStripeAdapter.SessionResult result = PayForceCheckoutControllerGuest.startCheckout(
            LIVE_TOKEN, 'https://example.invalid/guest-checkout', null
        );
        Test.stopTest();

        System.assertEquals(false, result.success, 'A link with nothing to charge must not open a session.');
        System.assertEquals(NO_AMOUNT_MESSAGE, result.errorMessage, 'The rejection must say there is no amount.');
        System.assertEquals(0, mock.callCount, 'A link with no amount must never reach the wire.');
    }

    // ================================================================ confirmCheckout

    @isTest
    static void confirmCheckoutRecordsAPaidSessionAsCaptured() {
        Scenario s = scenario(true, true);
        // Capture is automatic, so a finished session normally comes back paid rather than held.
        installMock(200, retrievedSessionBody(LIVE_TOKEN, 24999).replace('"unpaid"', '"paid"'));

        Test.startTest();
        PayForceGatewayService.AuthResult result =
            PayForceCheckoutControllerGuest.confirmCheckout(LIVE_TOKEN, SESSION_ID, null);
        Test.stopTest();

        System.assertEquals(true, result.success, 'A paid session is a successful payment.');
        List<Payment__c> payments = allPayments();
        System.assertEquals(1, payments.size(), 'Exactly one Payment__c must be written.');
        System.assertEquals('Captured', payments[0].Status__c, 'The money was taken, so there is nothing left to capture.');
        System.assertEquals('Auto', payments[0].Capture_Type__c, 'Nobody pressed Capture; Stripe took it on confirmation.');
    }

    @isTest
    static void confirmCheckoutRecordsAnAuthorizedPaymentAndSpendsTheLink() {
        Scenario s = scenario(true, true);
        installMock(200, retrievedSessionBody(LIVE_TOKEN, 24999));

        Test.startTest();
        PayForceGatewayService.AuthResult result =
            PayForceCheckoutControllerGuest.confirmCheckout(LIVE_TOKEN, SESSION_ID, null);
        Test.stopTest();

        System.assertEquals(true, result.success, 'A session Stripe confirms must authorise the payment.');
        System.assertEquals(PAYMENT_INTENT_ID, result.transactionToken, 'The gateway transaction token must be the payment intent.');

        List<Payment__c> payments = allPayments();
        System.assertEquals(1, payments.size(), 'Exactly one Payment__c must be written.');
        System.assertEquals('Authorized', payments[0].Status__c, 'A confirmed session writes an Authorized payment.');
        System.assertEquals('Manual', payments[0].Capture_Type__c, 'GatewayForce holds rather than captures.');
        System.assertEquals(AMOUNT, payments[0].Amount__c.setScale(2), 'The payment must carry the link amount.');
        System.assertEquals('Payment Link', payments[0].Initiation_Channel__c, 'A guest payment still arrives through a payment link.');
        System.assertEquals(PAYMENT_INTENT_ID, payments[0].Gateway_Transaction_Token__c, 'The opaque token must be recorded.');

        System.assertEquals(1, reloadLink(s.link.Id).Use_Count__c, 'A successful payment spends one use of the link.');
        System.assertEquals('Paid', reloadRequest(s.request.Id).Status__c, 'A one-time request moves to Paid.');
    }

    @isTest
    static void confirmCheckoutRefusesASessionThatNamesADifferentLink() {
        Scenario s = scenario(true, true);
        // A real, complete session - but its client_reference_id is somebody else's link. This is
        // the replay: one payer's success URL pointed at another payer's invoice.
        installMock(200, retrievedSessionBody('pf_guest_token_belonging_to_someone_else', 24999));

        Test.startTest();
        PayForceGatewayService.AuthResult result =
            PayForceCheckoutControllerGuest.confirmCheckout(LIVE_TOKEN, SESSION_ID, null);
        Test.stopTest();

        System.assertEquals(false, result.success, 'A session naming a different link must be refused.');
        System.assertEquals(INVALID_LINK_MESSAGE, result.errorMessage, 'The refusal gets the generic wording.');
        System.assertEquals(0, allPayments().size(), 'A refused confirmation must write no payment.');
        System.assertEquals(0, reloadLink(s.link.Id).Use_Count__c, 'A refused confirmation must not spend the link.');
    }

    @isTest
    static void confirmCheckoutReportsASessionStripeDoesNotRecognise() {
        Scenario s = scenario(true, true);
        installMock(404, '{"error":{"message":"No such checkout session"}}');

        Test.startTest();
        PayForceGatewayService.AuthResult result =
            PayForceCheckoutControllerGuest.confirmCheckout(LIVE_TOKEN, SESSION_ID, null);
        Test.stopTest();

        System.assertEquals(false, result.success, 'A session Stripe does not recognise cannot be confirmed.');
        System.assertNotEquals(null, result.errorMessage, 'The failure must be reported.');
        System.assertEquals(0, allPayments().size(), 'An unrecognised session must write no payment.');
        System.assertEquals(0, reloadLink(s.link.Id).Use_Count__c, 'An unrecognised session must not spend the link.');
    }

    @isTest
    static void confirmCheckoutRejectsABlankTokenOrSession() {
        scenario(true, true);
        PayForceGatewayMock mock = installMock(200, retrievedSessionBody(LIVE_TOKEN, 24999));

        Test.startTest();
        PayForceGatewayService.AuthResult noToken =
            PayForceCheckoutControllerGuest.confirmCheckout(null, SESSION_ID, null);
        PayForceGatewayService.AuthResult noSession =
            PayForceCheckoutControllerGuest.confirmCheckout(LIVE_TOKEN, '   ', null);
        Test.stopTest();

        System.assertEquals(false, noToken.success, 'A blank token confirms nothing.');
        System.assertEquals(INVALID_LINK_MESSAGE, noToken.errorMessage, 'A blank token gets the generic rejection.');
        System.assertEquals(false, noSession.success, 'A blank session id confirms nothing.');
        System.assertEquals(INVALID_LINK_MESSAGE, noSession.errorMessage, 'A blank session gets the generic rejection.');
        System.assertEquals(0, mock.callCount, 'Neither rejection may reach the wire.');
        System.assertEquals(0, allPayments().size(), 'Neither rejection may write a payment.');
    }

    @isTest
    static void confirmCheckoutNeverWritesTheSessionIdToTheAuditTrail() {
        scenario(true, true);
        installMock(200, retrievedSessionBody(LIVE_TOKEN, 24999));

        Test.startTest();
        PayForceCheckoutControllerGuest.confirmCheckout(LIVE_TOKEN, SESSION_ID, null);
        Test.stopTest();

        for (Audit_Log__c entry : [SELECT Id, Detail__c FROM Audit_Log__c]) {
            System.assertEquals(
                false,
                String.valueOf(entry.Detail__c).contains(SESSION_ID),
                'The checkout session id is a bearer value for the payment and must not reach the audit trail.'
            );
        }
    }

    // ================================================================ instalments
    //
    // The guest page renders the same instalment plan the Community page does, and reconciles a
    // returning payer's claim against what Stripe actually charged in exactly the same way.

    @isTest
    static void anEmiLinkReportsTheStoredPlanToTheGuestCheckout() {
        Scenario s = scenario(false, true);
        s.request.EMI_Months__c = 3;
        s.request.EMI_Principal_Amount__c = 240.00;
        s.request.EMI_Monthly_Amount__c = 85.00;
        s.request.EMI_Total_Payable__c = 255.00;
        s.request.EMI_Interest_Rate__c = 12.5;
        s.request.Amount__c = 255.00;
        update s.request;

        Test.startTest();
        PayForceCheckoutControllerGuest.GuestCheckoutContext context =
            PayForceCheckoutControllerGuest.getCheckoutContext(LIVE_TOKEN);
        Test.stopTest();

        System.assertEquals(true, context.valid, 'An EMI guest link is still a valid link.');
        System.assertEquals(3, context.emiMonths, 'The months must come from the stored plan.');
        System.assertEquals(240.00, context.emiPrincipal.setScale(2), 'The principal must come from its own field.');
        System.assertEquals(255.00, context.emiTotalPayable.setScale(2), 'The total payable must come from the stored plan.');
        System.assertEquals(
            15.00,
            context.emiTotalInterest.setScale(2),
            'Interest is derived as the total less the principal, never stored separately.'
        );
        System.assertEquals(
            85.00,
            context.emiFinalAmount.setScale(2),
            'The final instalment is the total less the months before it.'
        );
        System.assertEquals(3, context.emiInstalments.size(), 'The schedule must carry one row per instalment.');
        System.assertEquals(255.00, context.emiAmountDue.setScale(2), 'With nothing paid, everything is still due.');
    }

    @isTest
    static void confirmCheckoutSettlesOnlyTheInstalmentsStripeActuallyCharged() {
        Scenario s = scenario(true, true);
        s.request.EMI_Months__c = 3;
        s.request.EMI_Principal_Amount__c = 240.00;
        s.request.EMI_Monthly_Amount__c = 85.00;
        s.request.EMI_Total_Payable__c = 255.00;
        s.request.Amount__c = 255.00;
        update s.request;

        // The payer claims instalment 1, worth 85.00, and Stripe agrees it took 8500 minor units.
        installMock(200, retrievedSessionBody(LIVE_TOKEN, 8500));

        Test.startTest();
        PayForceGatewayService.AuthResult result =
            PayForceCheckoutControllerGuest.confirmCheckout(LIVE_TOKEN, SESSION_ID, '1');
        Test.stopTest();

        System.assertEquals(true, result.success, 'A matching instalment charge must be confirmed.');
        Payment_Request__c reloaded = reloadRequest(s.request.Id);
        System.assertNotEquals(null, reloaded.EMI_Instalments_Paid__c, 'The settled instalment must be recorded.');
        System.assertEquals(
            true,
            reloaded.EMI_Instalments_Paid__c.contains('1'),
            'Instalment 1 is what the payer paid and what must be marked settled.'
        );
        System.assertNotEquals(
            'Paid',
            reloaded.Status__c,
            'A plan with two instalments still owing must not be closed as Paid.'
        );
    }

    @isTest
    static void confirmCheckoutRecordsThePaymentButSettlesNothingWhenTheChargeDisagrees() {
        Scenario s = scenario(true, true);
        s.request.EMI_Months__c = 3;
        s.request.EMI_Principal_Amount__c = 240.00;
        s.request.EMI_Monthly_Amount__c = 85.00;
        s.request.EMI_Total_Payable__c = 255.00;
        s.request.Amount__c = 255.00;
        update s.request;

        /*
         * The payer claims instalment 1, worth 85.00, but Stripe says it took 10.00. The selection
         * travels on a URL the payer can edit, so the money is the authority: the payment happened
         * and is recorded, but nothing is marked settled because which instalment it paid is now
         * genuinely unknown.
         */
        installMock(200, retrievedSessionBody(LIVE_TOKEN, 1000));

        Test.startTest();
        PayForceGatewayService.AuthResult result =
            PayForceCheckoutControllerGuest.confirmCheckout(LIVE_TOKEN, SESSION_ID, '1');
        Test.stopTest();

        System.assertEquals(true, result.success, 'The charge happened, so the payment is still recorded.');
        List<Payment__c> payments = allPayments();
        System.assertEquals(1, payments.size(), 'The payment that actually happened must be written.');
        System.assertEquals(
            10.00,
            payments[0].Amount__c.setScale(2),
            'The recorded amount must be what Stripe charged, not what the payer claimed.'
        );
        System.assertEquals(
            null,
            reloadRequest(s.request.Id).EMI_Instalments_Paid__c,
            'When the charge and the claim disagree, no instalment may be marked settled.'
        );
    }

    // ================================================================ resilience

    @isTest
    static void getCheckoutContextFallsBackToTheLinkNameWithoutAPaymentRequest() {
        Merchant__c merchant = PayForceTestDataFactory.merchant();
        Payment_Request__c request = PayForceTestDataFactory.request(merchant, AMOUNT);
        Payment_Link__c link = PayForceTestDataFactory.link(request, LIVE_TOKEN);
        link.Payment_Request__c = null;
        update link;

        Test.startTest();
        PayForceCheckoutControllerGuest.GuestCheckoutContext context =
            PayForceCheckoutControllerGuest.getCheckoutContext(LIVE_TOKEN);
        Test.stopTest();

        System.assertEquals(true, context.valid, 'A link with no request is still a live link.');
        System.assertEquals(
            [SELECT Name FROM Payment_Link__c WHERE Id = :link.Id].Name,
            context.invoiceReference,
            'With no request to read, the reference falls back to the link name.'
        );
        System.assertEquals(null, context.amount, 'With no request there is no amount to report.');
    }

    // ------------------------------------------------------------------ dual capture mode

    /**
     * Routes by endpoint: the session retrieve GET and the capture POST are two different Stripe
     * calls in the one confirmCheckout transaction once PayForceAutoCapture is in the mix.
     */
    private class DualModeMock implements HttpCalloutMock {
        String sessionBody;
        Integer captureStatus;
        String captureBody;
        Integer captureCalls = 0;

        DualModeMock(String sessionBody, Integer captureStatus, String captureBody) {
            this.sessionBody = sessionBody;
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
                response.setBody(sessionBody);
            }
            return response;
        }
    }

    @isTest
    static void confirmCheckoutCapturesAutomaticallyWhenStripeAllowsIt() {
        Scenario s = scenario(false, false);
        s.gateway = PayForceTestDataFactory.gateway(s.merchant, true, 'Stripe');
        DualModeMock mock = new DualModeMock(
            retrievedSessionBody(LIVE_TOKEN, 24999), 200,
            '{"id":"' + PAYMENT_INTENT_ID + '","status":"succeeded"}'
        );
        Test.setMock(HttpCalloutMock.class, mock);

        Test.startTest();
        PayForceGatewayService.AuthResult result =
            PayForceCheckoutControllerGuest.confirmCheckout(LIVE_TOKEN, SESSION_ID, null);
        Test.stopTest();

        Assert.areEqual(1, mock.captureCalls, 'A held session is captured automatically, exactly once.');
        List<Payment__c> payments = allPayments();
        Assert.areEqual('Captured', payments[0].Status__c, 'Automatic capture took the money.');
        Assert.areEqual('Auto', payments[0].Capture_Type__c, 'Nobody pressed Capture for this one.');
        Assert.isTrue(String.isBlank(payments[0].Gateway_Error_Message__c),
            'A capture that worked leaves nothing for an operator to read.');
    }

    @isTest
    static void confirmCheckoutFallsBackToManualCaptureWhenStripeDeclinesIt() {
        Scenario s = scenario(false, false);
        s.gateway = PayForceTestDataFactory.gateway(s.merchant, true, 'Stripe');
        DualModeMock mock = new DualModeMock(
            retrievedSessionBody(LIVE_TOKEN, 24999), 402,
            '{"error":{"code":"card_declined","message":"The card was declined on capture."}}'
        );
        Test.setMock(HttpCalloutMock.class, mock);

        Test.startTest();
        PayForceGatewayService.AuthResult result =
            PayForceCheckoutControllerGuest.confirmCheckout(LIVE_TOKEN, SESSION_ID, null);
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
            PayForceCheckoutControllerGuest.authorizeBankPayment(LIVE_TOKEN, 'opaque_bank_token_1', 'Jane Payer', 'Test Bank');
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
            PayForceCheckoutControllerGuest.authorizeBankPayment(LIVE_TOKEN, 'opaque_bank_token_1', 'Jane Payer', null);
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
            PayForceCheckoutControllerGuest.authorizeBankPayment(LIVE_TOKEN, 'opaque_bank_token_1', 'Jane Payer', null);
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
        PayForceGatewayService.AuthResult blank = PayForceCheckoutControllerGuest.authorizeBankPayment('', 'opaque_bank_token_1', null, null);
        PayForceGatewayService.AuthResult unknown = PayForceCheckoutControllerGuest.authorizeBankPayment(UNKNOWN_TOKEN, 'opaque_bank_token_1', null, null);
        Test.stopTest();

        Assert.isFalse(blank.success, 'A blank token is refused.');
        Assert.isFalse(unknown.success, 'An unknown token is refused.');
        Assert.areEqual(0, mock.callCount, 'No callout for a link that does not resolve.');
        Assert.areEqual(0, allPayments().size(), 'Nothing is recorded.');
    }


    @isTest
    static void authorizeBankPaymentRefusesACommunityAudienceLink() {
        communityScenario(false);
        PayForceGatewayMock mock = installMock(200, AUTHNET_APPROVED_BODY);

        Test.startTest();
        PayForceGatewayService.AuthResult result =
            PayForceCheckoutControllerGuest.authorizeBankPayment(LIVE_TOKEN, 'opaque_bank_token_1', null, null);
        Test.stopTest();

        Assert.isFalse(result.success, 'A Guest cannot pay a link raised for a signed-in payer.');
        Assert.areEqual(0, mock.callCount, 'No callout for a refused audience.');
        Assert.areEqual(0, allPayments().size(), 'Nothing is recorded.');
    }
}
