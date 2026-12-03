/**
 * PayForceCheckoutDesignTest
 * ==========================
 * Covers the one resolver that the Community checkout, the Guest checkout and the Config Hub's
 * Live Portal preview all build from.
 *
 * THE TESTS THAT MATTER MOST
 *   The ordering rules. A merchant's arrangement is stored as free text in a Text(255), which means
 *   it can arrive truncated, hand-edited, written by an older build or carrying an id this release
 *   has never heard of. Every one of those has to degrade to a COMPLETE, renderable checkout,
 *   because the failure mode is a payment page silently missing its amount or its pay button.
 *   Four tests hold that line.
 *
 * THE REST
 *   The validation that stops a Site_Configuration__c value reaching an inline style: colours must
 *   be bare hex literals, URLs must be http(s), font sizes must be sane. These are the CSS and
 *   markup injection guards for a page served to anonymous payers.
 */
@isTest
private class PayForceCheckoutDesignTest {
    private static final String INVERTED_GROUND = '#F7F8F0';
    private static final String INVERTED_CARD = '#355872';
    private static final String INVERTED_ACCENT = '#9CD5FF';
    private static final String INVERTED_MUTED = '#7AAACE';

    // ================================================================ ordering

    @isTest
    static void aBlankOrderIsTheShippedOrder() {
        Test.startTest();
        PayForceCheckoutDesign.Surface surface = PayForceCheckoutDesign.build(null);
        Test.stopTest();

        System.assertEquals(
            PayForceCheckoutDesign.SECTION_IDS,
            surface.sectionOrder,
            'A merchant who has never rearranged anything gets the shipped section order.'
        );
        System.assertEquals(
            PayForceCheckoutDesign.ROW_IDS,
            surface.rowOrder,
            'A merchant who has never rearranged anything gets the shipped row order.'
        );
    }

    @isTest
    static void aStoredOrderIsHonouredExactly() {
        Merchant__c merchant = PayForceTestDataFactory.merchant();
        Site_Configuration__c configuration = PayForceTestDataFactory.siteConfig(merchant);
        configuration.Section_Order__c = 'footer,card,header';
        configuration.Card_Row_Order__c =
            'button,amount,merchant,meta,emi,customer,methods,cardnumber,expiry,name,disclaimer';
        update configuration;

        Test.startTest();
        PayForceCheckoutDesign.Surface surface = PayForceCheckoutDesign.build(reload(configuration.Id));
        Test.stopTest();

        System.assertEquals(
            new List<String>{ 'footer', 'card', 'header' },
            surface.sectionOrder,
            'The arrangement a merchant dragged out is what the checkout renders.'
        );
        System.assertEquals(
            'button',
            surface.rowOrder[0],
            'A row moved to the top of the card stays at the top of the card.'
        );
    }

    @isTest
    static void aRowMissingFromTheStoredOrderIsStillRendered() {
        Merchant__c merchant = PayForceTestDataFactory.merchant();
        Site_Configuration__c configuration = PayForceTestDataFactory.siteConfig(merchant);
        // Truncated, or written before some of these rows existed. Either way the payer must still
        // get an amount and a button.
        configuration.Card_Row_Order__c = 'merchant,amount';
        update configuration;

        Test.startTest();
        PayForceCheckoutDesign.Surface surface = PayForceCheckoutDesign.build(reload(configuration.Id));
        Test.stopTest();

        System.assertEquals(
            PayForceCheckoutDesign.ROW_IDS.size(),
            surface.rowOrder.size(),
            'Every known row is rendered. A stored order that forgot one must never make it vanish ' +
                'from a live checkout - the payment field and the pay button are among them.'
        );
        System.assertEquals('merchant', surface.rowOrder[0], 'What the stored order did name keeps its place.');
        System.assertEquals('amount', surface.rowOrder[1], 'What the stored order did name keeps its place.');
        System.assertEquals(
            true,
            surface.rowOrder.contains('cardnumber') &&
                surface.rowOrder.contains('expiry') &&
                surface.rowOrder.contains('button'),
            'The rows the stored order omitted are appended rather than dropped. The card fields ' +
                'and the pay button are among them, so dropping one would leave a payment page ' +
                'nobody can pay from.'
        );
    }

    @isTest
    static void anUnknownOrDuplicatedIdIsIgnored() {
        Merchant__c merchant = PayForceTestDataFactory.merchant();
        Site_Configuration__c configuration = PayForceTestDataFactory.siteConfig(merchant);
        /*
         * `payment` is the id an interim build used, when the card was one Payment Element rather
         * than three split fields; `cvv` never existed at all. A stored order written by either
         * must not confuse this one - the CVV really is a field now, but it lives inside the
         * `expiry` row beside MM/YY and is not arrangeable on its own.
         */
        configuration.Card_Row_Order__c = 'amount,payment,amount,cvv,merchant';
        update configuration;

        Test.startTest();
        PayForceCheckoutDesign.Surface surface = PayForceCheckoutDesign.build(reload(configuration.Id));
        Test.stopTest();

        System.assertEquals(false, surface.rowOrder.contains('payment'), 'An id this build no longer knows is dropped.');
        System.assertEquals(false, surface.rowOrder.contains('cvv'), 'An id this build has never known is dropped.');
        System.assertEquals('amount', surface.rowOrder[0], 'The first legal id keeps its place.');
        System.assertEquals('merchant', surface.rowOrder[1], 'A repeated id is counted once, not twice.');
        System.assertEquals(
            PayForceCheckoutDesign.ROW_IDS.size(),
            surface.rowOrder.size(),
            'The result is still every row exactly once.'
        );
    }

    // ================================================================ the injection guards

    @isTest
    static void aColourThatIsNotAHexLiteralIsDiscarded() {
        Merchant__c merchant = PayForceTestDataFactory.merchant();
        Site_Configuration__c configuration = PayForceTestDataFactory.siteConfig(merchant);
        /*
         * These land in an inline style on a page served to anonymous payers. The fields are Text(7)
         * so a full payload cannot be stored, but five characters is all an injection needs:
         * 'red;}' closes the declaration and opens a block.
         */
        configuration.Background_Color__c = 'red;}';
        configuration.Primary_Color__c = 'url(x)';
        configuration.Accent_Color__c = 'inherit';
        update configuration;

        Test.startTest();
        PayForceCheckoutDesign.Surface surface = PayForceCheckoutDesign.build(reload(configuration.Id));
        Test.stopTest();

        System.assertEquals(INVERTED_GROUND, surface.theme.get('ground'), 'A CSS statement separator is refused.');
        System.assertEquals(INVERTED_CARD, surface.theme.get('card'), 'A CSS function is not a hex literal.');
        System.assertEquals(INVERTED_ACCENT, surface.theme.get('accent'), 'A CSS keyword is not a hex literal.');
        System.assertEquals(
            false,
            surface.theme.get('ground').contains(';'),
            'No theme value may carry a statement separator into the renderer.'
        );
    }

    @isTest
    static void onlyAnHttpUrlReachesTheLogoOrTheBackground() {
        Merchant__c merchant = PayForceTestDataFactory.merchant();
        Site_Configuration__c configuration = PayForceTestDataFactory.siteConfig(merchant);
        // The logo becomes an img src and the background becomes a CSS url(). Neither may carry a
        // javascript: scheme, and neither may close the url() it is written into.
        configuration.Logo_URL__c = 'javascript:alert(1)';
        configuration.Background_Image_URL__c = 'https://example.invalid/bg.png") ; background: red; x: url("';
        update configuration;

        Test.startTest();
        PayForceCheckoutDesign.Surface surface = PayForceCheckoutDesign.build(reload(configuration.Id));
        Test.stopTest();

        System.assertEquals(null, surface.logoUrl, 'A javascript: URL never reaches an img src.');
        System.assertEquals(
            null,
            surface.backgroundImageUrl,
            'A URL carrying a quote or a space could close the url() it is written into, so it is dropped.'
        );
    }

    @isTest
    static void anUploadedImageReachesTheCheckout() {
        Merchant__c merchant = PayForceTestDataFactory.merchant();
        Site_Configuration__c configuration = PayForceTestDataFactory.siteConfig(merchant);
        /*
         * How the Config Hub actually stores an upload: FileReader.readAsDataURL, into the
         * companion Long Text Area. Logo_URL__c and Background_Image_URL__c are Url fields capped
         * at 255 characters, so an upload could never live there - the DML failed and an admin got
         * "The portal design could not be saved." with nothing to act on.
         */
        String pixel = 'data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==';
        configuration.Background_Image_Data__c = pixel;
        configuration.Logo_Image_Data__c = pixel;
        update configuration;

        Test.startTest();
        PayForceCheckoutDesign.Surface surface = PayForceCheckoutDesign.build(reload(configuration.Id));
        Test.stopTest();

        System.assertEquals(
            pixel,
            surface.backgroundImageUrl,
            'An uploaded background must reach the checkout. Refusing data URIs here would drop ' +
                'every uploaded image from the page while the preview went on showing it.'
        );
        System.assertEquals(pixel, surface.logoUrl, 'And an uploaded logo.');
    }

    @isTest
    static void uploadedDataBeatsAPastedAddress() {
        Merchant__c merchant = PayForceTestDataFactory.merchant();
        Site_Configuration__c configuration = PayForceTestDataFactory.siteConfig(merchant);
        String pixel = 'data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==';
        configuration.Logo_URL__c = 'https://example.invalid/old-logo.png';
        configuration.Logo_Image_Data__c = pixel;
        update configuration;

        Test.startTest();
        PayForceCheckoutDesign.Surface surface = PayForceCheckoutDesign.build(reload(configuration.Id));
        Test.stopTest();

        System.assertEquals(
            pixel,
            surface.logoUrl,
            'With both set the upload wins, matching what the Config Hub loads back into its form. ' +
                'Otherwise a merchant uploads a new logo and the checkout keeps showing the old link.'
        );
    }

    @isTest
    static void aScriptableOrMistypedDataUriIsRefused() {
        Test.startTest();
        /*
         * SVG is an image to a browser and a script host to an attacker, and these render on a page
         * served to anonymous payers. Everything below has to be refused whatever it claims to be.
         */
        String svg = PayForceCheckoutDesign.webUrlOrNull(
            'data:image/svg+xml;base64,PHN2ZyBvbmxvYWQ9ImFsZXJ0KDEpIj48L3N2Zz4='
        );
        String html = PayForceCheckoutDesign.webUrlOrNull('data:text/html;base64,PHNjcmlwdD4=');
        String unencoded = PayForceCheckoutDesign.webUrlOrNull('data:image/png,<svg onload=alert(1)>');
        String quoteBreak = PayForceCheckoutDesign.webUrlOrNull('data:image/png;base64,AAA") ; background: red; x: url("');
        Test.stopTest();

        System.assertEquals(null, svg, 'An SVG data URI can carry script and is refused.');
        System.assertEquals(null, html, 'A non-image media type is refused.');
        System.assertEquals(null, unencoded, 'Only base64 is accepted; a raw payload is refused.');
        System.assertEquals(
            null,
            quoteBreak,
            'A value carrying a quote could close the url() it is written into, so it is refused.'
        );
    }

    @isTest
    static void aGoodUrlSurvives() {
        Merchant__c merchant = PayForceTestDataFactory.merchant();
        Site_Configuration__c configuration = PayForceTestDataFactory.siteConfig(merchant);
        configuration.Logo_URL__c = 'https://example.invalid/logo.png';
        update configuration;

        Test.startTest();
        PayForceCheckoutDesign.Surface surface = PayForceCheckoutDesign.build(reload(configuration.Id));
        Test.stopTest();

        System.assertEquals(
            'https://example.invalid/logo.png',
            surface.logoUrl,
            'The guard refuses dangerous URLs, not ordinary ones.'
        );
    }

    // ================================================================ typography and chrome

    @isTest
    static void typographyResolvesToNumbersTheRendererCanUse() {
        Merchant__c merchant = PayForceTestDataFactory.merchant();
        Site_Configuration__c configuration = PayForceTestDataFactory.siteConfig(merchant);
        configuration.Font_Size__c = '16px';
        configuration.Heading_Weight__c = 'Bold';
        configuration.Body_Weight__c = 'Medium';
        update configuration;

        Test.startTest();
        PayForceCheckoutDesign.Surface surface = PayForceCheckoutDesign.build(reload(configuration.Id));
        Test.stopTest();

        System.assertEquals('16', surface.fontSize, '"16px" and "16" mean the same thing; the renderer adds the unit.');
        System.assertEquals('700', surface.headingWeight, 'Bold is 700 to CSS.');
        System.assertEquals('500', surface.bodyWeight, 'Medium is 500 to CSS.');
    }

    @isTest
    static void anAbsurdFontSizeFallsBack() {
        /*
         * The guard is exercised directly rather than through a record, because Font_Size__c is a
         * restricted picklist and the platform refuses to store a value like this at all. That is a
         * second line, not the line being tested: the picklist constrains what the Config Hub can
         * save, and this guard constrains what the renderer can be handed - including by a value
         * that predates the restriction, or one written by an integration.
         */
        Test.startTest();
        String absurd = PayForceCheckoutDesign.fontSizeOrDefault('400px');
        String tiny = PayForceCheckoutDesign.fontSizeOrDefault('2');
        String nonsense = PayForceCheckoutDesign.fontSizeOrDefault('large');
        String good = PayForceCheckoutDesign.fontSizeOrDefault('16px');
        Test.stopTest();

        System.assertEquals('14', absurd, 'A size far outside a sane range is refused rather than rendered.');
        System.assertEquals('14', tiny, 'An unreadably small size is refused too.');
        System.assertEquals('14', nonsense, 'A value carrying no digits falls back.');
        System.assertEquals('16', good, 'An ordinary size passes through, unit stripped.');
    }

    @isTest
    static void theChromeIsCarriedThrough() {
        Merchant__c merchant = PayForceTestDataFactory.merchant();
        Site_Configuration__c configuration = PayForceTestDataFactory.siteConfig(merchant);
        configuration.Show_Portal_Branding__c = true;
        configuration.Header_Text__c = 'Welcome to the Payments Portal';
        configuration.Logo_Placement__c = 'Left';
        configuration.Show_Footer__c = true;
        configuration.Footer_Text__c = 'Questions? Call us.';
        configuration.Copyright_Text__c = '(c) Example';
        configuration.Footer_Alignment__c = 'Right';
        update configuration;

        Test.startTest();
        PayForceCheckoutDesign.Surface surface = PayForceCheckoutDesign.build(reload(configuration.Id));
        Test.stopTest();

        System.assertEquals(true, surface.showHeader, 'Portal branding on means the checkout draws a header.');
        System.assertEquals('Welcome to the Payments Portal', surface.headerText, 'The header text travels.');
        System.assertEquals('Left', surface.logoPlacement, 'The placement travels.');
        System.assertEquals(true, surface.showFooter, 'The footer travels.');
        System.assertEquals('Questions? Call us.', surface.footerText, 'The footer text travels.');
        System.assertEquals('(c) Example', surface.copyrightText, 'The copyright travels.');
        System.assertEquals('Right', surface.footerAlignment, 'The alignment travels.');
    }

    @isTest
    static void inkIsReadOffTheSurfaceItSitsOn() {
        Merchant__c merchant = PayForceTestDataFactory.merchant();
        Site_Configuration__c configuration = PayForceTestDataFactory.siteConfig(merchant);
        // A white card is the shipped default now. Ink copied from the ground would be white on
        // white, and the checkout would render as an empty box.
        configuration.Primary_Color__c = '#FFFFFF';
        configuration.Background_Color__c = '#FFFFFF';
        update configuration;

        Test.startTest();
        PayForceCheckoutDesign.Surface surface = PayForceCheckoutDesign.build(reload(configuration.Id));
        Test.stopTest();

        System.assertNotEquals(
            '#FFFFFF',
            surface.theme.get('ink'),
            'Ink on a white card must not be white.'
        );
        System.assertNotEquals(
            '#FFFFFF',
            surface.theme.get('pageInk'),
            'Ink on a white ground must not be white either - the header and footer sit there.'
        );
    }

    @isTest
    static void theSelectClauseFetchesEveryFieldTheBuilderReads() {
        Merchant__c merchant = PayForceTestDataFactory.merchant();
        PayForceTestDataFactory.siteConfig(merchant);
        Id merchantId = merchant.Id;

        Test.startTest();
        /*
         * The guard against the drift this whole class exists to remove. Both checkout controllers
         * query through this clause; if a field were added to build() and not to the clause, the
         * query would return it unpopulated and the design would silently lose a setting. Running
         * the real query proves every named field is real and selectable.
         */
        List<Site_Configuration__c> rows = Database.query(
            'SELECT ' + PayForceCheckoutDesign.selectClause() +
            ' FROM Site_Configuration__c WHERE Merchant__c = :merchantId LIMIT 1'
        );
        PayForceCheckoutDesign.Surface surface = PayForceCheckoutDesign.build(rows.isEmpty() ? null : rows[0]);
        Test.stopTest();

        System.assertEquals(1, rows.size(), 'The clause must select a real row.');
        System.assertNotEquals(null, surface.theme.get('font'), 'A surface built from it is complete.');
        System.assertEquals(INVERTED_MUTED, surface.theme.get('muted'), 'Muted came through the clause.');
    }

    // ================================================================ audience parity
    //
    // The requirement this whole refactor exists to satisfy: a Community payer and a Guest payer
    // see the same page, and both see what the Config Hub previewed. The preview and the checkout
    // share a component, which a test cannot assert from Apex - but the DESIGN the two controllers
    // hand that component can be compared directly, and if those agree the rendering must too.

    @isTest
    static void bothAudiencesResolveTheSameDesignForTheSameLink() {
        Merchant__c merchant = PayForceTestDataFactory.merchant();
        Site_Configuration__c configuration = PayForceTestDataFactory.siteConfig(merchant);
        configuration.Primary_Color__c = '#123456';
        configuration.Accent_Color__c = '#ABCDEF';
        configuration.Show_Portal_Branding__c = true;
        configuration.Header_Text__c = 'Pay Example Ltd';
        configuration.Show_Footer__c = true;
        configuration.Footer_Text__c = 'Thanks for your business.';
        configuration.Card_Row_Order__c =
            'amount,merchant,meta,emi,customer,methods,cardnumber,expiry,name,button,disclaimer';
        configuration.Section_Order__c = 'card,header,footer';
        update configuration;

        Payment_Request__c request = PayForceTestDataFactory.request(merchant, 249.99);
        Payment_Link__c link = PayForceTestDataFactory.link(request, 'pf_parity_token_9c1f20ab');

        Test.startTest();
        PayForceCheckoutControllerGuest.GuestCheckoutContext guest =
            PayForceCheckoutControllerGuest.getCheckoutContext(link.Link_Token__c);
        PayForceCheckoutController.CheckoutContext community =
            PayForceCheckoutController.getCheckoutContext(link.Link_Token__c);
        Test.stopTest();

        System.assertEquals(true, guest.valid, 'The fixture link must resolve for the guest controller.');
        System.assertEquals(true, community.valid, 'The fixture link must resolve for the community controller.');

        System.assertEquals(
            JSON.serialize(community.design),
            JSON.serialize(guest.design),
            'The two audiences must be handed an identical design. They render it with the same ' +
                'component, so any difference here is a difference a payer would see - and the ' +
                'requirement is that the Community and Guest checkouts look exactly the same.'
        );

        // Spot checks, so a failure says WHICH part drifted rather than only that something did.
        System.assertEquals('#123456', guest.design.theme.get('card'), 'The merchant colour reaches the guest page.');
        System.assertEquals('#123456', community.design.theme.get('card'), 'And the community page.');
        System.assertEquals(
            new List<String>{ 'card', 'header', 'footer' },
            guest.design.sectionOrder,
            'The arranged section order reaches the guest page.'
        );
        System.assertEquals(
            'amount',
            community.design.rowOrder[0],
            'The arranged row order reaches the community page.'
        );
        System.assertEquals(true, community.design.showHeader, 'Chrome the preview draws is drawn on the checkout.');
        System.assertEquals(
            'Thanks for your business.',
            guest.design.footerText,
            'Footer text configured in the Config Hub reaches a payer.'
        );
    }

    @isTest
    static void bothAudiencesReportTheSameEnabledMethods() {
        Merchant__c merchant = PayForceTestDataFactory.merchant();
        PayForceTestDataFactory.siteConfig(merchant);
        PayForceTestDataFactory.paymentMethod(merchant, 'Credit Card', true);
        PayForceTestDataFactory.paymentMethod(merchant, 'ACH', true);
        PayForceTestDataFactory.paymentMethod(merchant, 'Apple Pay', false);

        Payment_Request__c request = PayForceTestDataFactory.request(merchant, 99.00);
        Payment_Link__c link = PayForceTestDataFactory.link(request, 'pf_parity_token_methods_4d20');

        Test.startTest();
        PayForceCheckoutControllerGuest.GuestCheckoutContext guest =
            PayForceCheckoutControllerGuest.getCheckoutContext(link.Link_Token__c);
        PayForceCheckoutController.CheckoutContext community =
            PayForceCheckoutController.getCheckoutContext(link.Link_Token__c);
        Test.stopTest();

        System.assertEquals(
            community.paymentMethods,
            guest.paymentMethods,
            'The method chips are the same list for both audiences, read from the same records the ' +
                'Config Hub preview reads.'
        );
        System.assertEquals(2, guest.paymentMethods.size(), 'Only the enabled methods travel.');
        System.assertEquals(
            false,
            guest.paymentMethods.contains('Apple Pay'),
            'A method switched off in the Config Hub is absent from the checkout, as it is from the preview.'
        );
    }

    private static Site_Configuration__c reload(Id configurationId) {
        List<Site_Configuration__c> rows = Database.query(
            'SELECT ' + PayForceCheckoutDesign.selectClause() +
            ' FROM Site_Configuration__c WHERE Id = :configurationId LIMIT 1'
        );
        return rows.isEmpty() ? null : rows[0];
    }
}