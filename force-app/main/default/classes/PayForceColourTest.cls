/**
 * Cover for the contrast helper, and for the checkout theme that now uses it.
 *
 * The bug this locks down had no error and no failing test: the checkout rendered an empty box
 * because every line of text was white on a white card. Nothing threw. The only way to catch it
 * is to assert that ink and card are never the same colour.
 */
@IsTest
private class PayForceColourTest {
    @IsTest
    static void lightSurfacesTakeDarkInk() {
        Test.startTest();
        String onWhite = PayForceColour.inkOn('#FFFFFF');
        String onNearWhite = PayForceColour.inkOn('#F7F8F0');
        String onPaleBlue = PayForceColour.inkOn('#9CD5FF');
        Test.stopTest();

        Assert.areEqual('#16171A', onWhite, 'White is the case that rendered the page blank.');
        Assert.areEqual('#16171A', onNearWhite, 'The old ground colour is light too.');
        Assert.areEqual('#16171A', onPaleBlue, 'A pale accent is a light surface.');
    }

    @IsTest
    static void darkSurfacesTakeLightInk() {
        Test.startTest();
        String onNavy = PayForceColour.inkOn('#355872');
        String onBlack = PayForceColour.inkOn('#000000');
        String onBrandBlue = PayForceColour.inkOn('#0176D3');
        Test.stopTest();

        Assert.areEqual('#FFFFFF', onNavy, 'The old card colour is dark.');
        Assert.areEqual('#FFFFFF', onBlack, 'Black is dark.');
        Assert.areEqual('#FFFFFF', onBrandBlue, 'The pay button is blue and its label is white.');
    }

    /**
     * Green weighs far more than blue in the formula. A plain channel average would call pure
     * blue light and put black on it, which is unreadable - so this is not an incidental case.
     */
    @IsTest
    static void weighsChannelsRatherThanAveragingThem() {
        Test.startTest();
        String onPureBlue = PayForceColour.inkOn('#0000FF');
        String onPureGreen = PayForceColour.inkOn('#00FF00');
        Test.stopTest();

        Assert.areEqual('#FFFFFF', onPureBlue, 'Pure blue is dark despite a high channel value.');
        Assert.areEqual('#16171A', onPureGreen, 'Pure green is light.');
    }

    @IsTest
    static void shorthandAndMissingHashAreBothColours() {
        Test.startTest();
        String shorthand = PayForceColour.inkOn('#fff');
        String noHash = PayForceColour.inkOn('FFFFFF');
        String padded = PayForceColour.inkOn('  #FFFFFF  ');
        Test.stopTest();

        Assert.areEqual('#16171A', shorthand, '#fff is #ffffff.');
        Assert.areEqual('#16171A', noHash, 'A missing hash is still a colour.');
        Assert.areEqual('#16171A', padded, 'Whitespace is trimmed.');
    }

    /** Anything unreadable falls to dark ink, because a light default is what caused the blank page. */
    @IsTest
    static void rubbishFallsToDarkInk() {
        Test.startTest();
        List<String> results = new List<String>{
            PayForceColour.inkOn(null),
            PayForceColour.inkOn(''),
            PayForceColour.inkOn('   '),
            PayForceColour.inkOn('rebeccapurple'),
            PayForceColour.inkOn('#12345'),
            PayForceColour.inkOn('#gggggg')
        };
        Test.stopTest();

        for (String r : results) {
            Assert.areEqual('#16171A', r, 'An unparseable colour must not produce white ink.');
        }
    }

    /**
     * The regression itself, at the level the payer sees it: a merchant whose card is white must
     * not be handed ink that is also white.
     */
    @IsTest
    static void aWhiteCheckoutIsStillReadable() {
        Merchant__c m = PayForceTestDataFactory.merchant();
        Site_Configuration__c cfg = PayForceTestDataFactory.siteConfig(m);
        update new Site_Configuration__c(
            Id = cfg.Id,
            Background_Color__c = '#FFFFFF',
            Primary_Color__c = '#FFFFFF',
            Accent_Color__c = '#0176D3'
        );
        Gateway_Connection__c gc = PayForceTestDataFactory.gateway(m, true);
        Payment_Request__c request = PayForceTestDataFactory.request(m, 1250.00);
        String token = 'colourtest' + String.valueOf(System.currentTimeMillis());
        PayForceTestDataFactory.link(request, token);

        Test.startTest();
        PayForceCheckoutController.CheckoutContext ctx =
            PayForceCheckoutController.getCheckoutContext(token);
        Test.stopTest();

        Assert.isNotNull(ctx.theme, 'A checkout always carries a theme.');
        Assert.areEqual('#FFFFFF', ctx.theme.get('card'), 'The merchant chose a white card.');
        Assert.areNotEqual(
            ctx.theme.get('card'),
            ctx.theme.get('ink'),
            'Ink must never match the surface it sits on - that is an invisible page.'
        );
        Assert.areEqual('#16171A', ctx.theme.get('ink'), 'A white card takes dark ink.');
        Assert.areEqual('#FFFFFF', ctx.theme.get('btnInk'), 'The blue pay button takes a white label.');
        Assert.areNotEqual(
            ctx.theme.get('accent'),
            ctx.theme.get('btnInk'),
            'The button label must not match the button.'
        );
    }
}