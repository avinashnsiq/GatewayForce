/**
 * PayForceCheckoutDesign
 * ======================
 * THE one place a Site_Configuration__c row becomes a checkout's appearance.
 *
 * WHY THIS CLASS EXISTS
 *   The Config Hub's Live Portal preview and the checkout page a payer actually lands on are two
 *   different components in two different contexts, and they were drifting: the preview drew a
 *   header, a footer, a logo, a background image and a font size that the checkout ignored
 *   completely, and the checkout drew an invoice reference and a due date the preview never showed.
 *   A merchant designed one thing and shipped another.
 *
 *   Neither side resolves configuration for itself any more. Both call this class, get the same
 *   Surface back, and hand it to the same renderer (c/payforceCheckoutSurface). Keeping them in
 *   step is not a matter of remembering to change both - there is only one thing to change.
 *
 * WHAT IS AND IS NOT VALIDATED HERE
 *   Every colour is re-checked against a strict hex pattern and every font against a safe-character
 *   pattern before it leaves this class, because the renderer writes them straight into an inline
 *   `style` and an unvalidated Site_Configuration__c value would be a CSS injection vector on a page
 *   served to anonymous payers. Text fields (header text, footer text, copyright) are NOT escaped
 *   here: they travel as data and LWC's template engine escapes them on render. Anything that ends
 *   up in a URL - the logo, the background image - is restricted to an http(s) address or a base64
 *   image data URI, so a `javascript:` value cannot reach an img src or a CSS url(), and an SVG
 *   cannot smuggle script onto a page served to anonymous payers.
 *
 * ORDERING
 *   The section and row order a merchant drags out in the preview is persisted on
 *   Site_Configuration__c and resolved here. Resolution is deliberately forgiving: an unknown id is
 *   dropped and a known id the stored value forgot is appended in its shipped position, so a value
 *   written by an older build, or edited by hand, can never make a row disappear from a checkout.
 */
public with sharing class PayForceCheckoutDesign {
    // ------------------------------------------------------------------ contract types

    /** Everything the checkout surface needs to draw itself, for either audience. */
    public class Surface {
        /** The ten --pf-* custom properties, already validated. */
        @AuraEnabled public Map<String, String> theme = new Map<String, String>();

        /** Top-level blocks, in the merchant's order. Values from SECTION_IDS. */
        @AuraEnabled public List<String> sectionOrder = new List<String>();

        /** Rows inside the payment card, in the merchant's order. Values from ROW_IDS. */
        @AuraEnabled public List<String> rowOrder = new List<String>();

        // ---- chrome -------------------------------------------------------------
        @AuraEnabled public Boolean showHeader = false;
        @AuraEnabled public String headerText;
        @AuraEnabled public String headerBackgroundColor;
        @AuraEnabled public String headerTextColor;
        /** Left, Center or Right. Drives both the logo and the header text. */
        @AuraEnabled public String logoPlacement;
        @AuraEnabled public String logoUrl;

        @AuraEnabled public Boolean showFooter = false;
        @AuraEnabled public Boolean showLogoInFooter = false;
        @AuraEnabled public String footerText;
        @AuraEnabled public String footerBackgroundColor;
        @AuraEnabled public String footerTextColor;
        @AuraEnabled public String copyrightText;
        @AuraEnabled public String socialLinks;
        @AuraEnabled public String footerAlignment;

        // ---- typography and ground ----------------------------------------------
        @AuraEnabled public String backgroundImageUrl;
        /** A bare number of pixels, e.g. "14". The renderer appends the unit. */
        @AuraEnabled public String fontSize;
        /** A numeric CSS weight, e.g. "800". */
        @AuraEnabled public String headingWeight;
        @AuraEnabled public String bodyWeight;

        @AuraEnabled public String layout;
    }

    // ------------------------------------------------------------------ the vocabulary

    /**
     * The blocks a checkout is made of. Order here is the shipped default and the fallback for
     * anything the stored value does not name.
     */
    public static final List<String> SECTION_IDS = new List<String>{ 'header', 'card', 'footer' };

    /**
     * The rows inside the payment card, and the shipped order.
     *
     * This list is the contract between the preview and the checkout: both render exactly these
     * ids and nothing else, so a merchant can arrange any of them and a payer will see the result.
     *
     * WHY cardnumber, expiry AND name ARE SEPARATE ROWS
     *   Because the real page really does have three separate fields. They are Stripe's split card
     *   elements - cardNumber, cardExpiry and cardCvc - each its own iframe, mounted inside our own
     *   labelled boxes and styled from our own theme. The payer types into Stripe's document, so no
     *   card number reaches this origin, and yet the layout is entirely ours.
     *
     *   An earlier build collapsed all of it into one `payment` row, because the single Payment
     *   Element renders its own fields and cannot be taken apart. That was true of the Element, not
     *   of Stripe: the split elements exist precisely so a checkout can look like its own product.
     *   A stored order naming the old `payment` id simply drops it and picks up these instead - see
     *   resolveOrder.
     *
     *   `customer` and `name` are ordinary inputs of ours. A person's name is not card data.
     */
    public static final List<String> ROW_IDS = new List<String>{
        'merchant', 'amount', 'meta', 'emi', 'customer', 'methods',
        'cardnumber', 'expiry', 'name', 'button', 'disclaimer'
    };

    // ------------------------------------------------------------------ theme keys

    private static final String THEME_KEY_GROUND = 'ground';
    private static final String THEME_KEY_CARD = 'card';
    private static final String THEME_KEY_INK = 'ink';
    private static final String THEME_KEY_MUTED = 'muted';
    private static final String THEME_KEY_ACCENT = 'accent';
    private static final String THEME_KEY_FONT = 'font';
    private static final String THEME_KEY_BTN_INK = 'btnInk';
    /** The ink that reads on the PAGE rather than on the card - headings outside the panel. */
    private static final String THEME_KEY_PAGE_INK = 'pageInk';

    // ------------------------------------------------------------------ defaults

    private static final String DEFAULT_GROUND = '#F7F8F0';
    private static final String DEFAULT_CARD = '#355872';
    private static final String DEFAULT_ACCENT = '#9CD5FF';
    private static final String DEFAULT_MUTED = '#7AAACE';
    private static final String DEFAULT_LAYOUT = 'Single Card';
    private static final String DEFAULT_FONT_SIZE = '14';
    private static final String DEFAULT_ALIGNMENT = 'Center';

    private static final String SYSTEM_FONT_STACK = '-apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, Helvetica, Arial, sans-serif';

    private static final Map<String, String> FONT_STACK_BY_FAMILY = new Map<String, String>{
        'inter' => SYSTEM_FONT_STACK,
        'manrope' => SYSTEM_FONT_STACK,
        'salesforce sans' => SYSTEM_FONT_STACK,
        'georgia' => 'Georgia, "Times New Roman", serif',
        'arial' => 'Arial, Helvetica, sans-serif',
        'helvetica' => 'Helvetica, Arial, sans-serif',
        'roboto' => 'Roboto, Arial, sans-serif'
    };

    /** The Config Hub's weight names, as the numbers CSS actually takes. */
    private static final Map<String, String> WEIGHT_BY_NAME = new Map<String, String>{
        'regular' => '400',
        'medium' => '500',
        'semibold' => '600',
        'bold' => '700',
        'extrabold' => '800'
    };

    private static final Set<String> ALIGNMENTS = new Set<String>{ 'Left', 'Center', 'Right' };

    /** A colour is a three or six digit hex literal and nothing else. */
    private static final Pattern HEX_COLOUR = Pattern.compile('^#(?:[0-9A-Fa-f]{3}|[0-9A-Fa-f]{6})$');

    /** A hosted address. No quote, bracket or whitespace, so it cannot close the url() it sits in. */
    private static final Pattern WEB_URL = Pattern.compile('(?i)^https?://[^\\s"\'<>()]+$');

    /**
     * An uploaded image, as the Config Hub's FileReader produces it.
     *
     * Only image media types, and only base64 - so `data:text/html`, an SVG carrying script, and
     * any unencoded payload are all refused. The character class is the base64 alphabet and
     * nothing else, which means the value cannot contain a quote, a bracket or whitespace and
     * therefore cannot break out of the url() or the src it is written into.
     *
     * SVG is deliberately absent. It is an image to a browser and a script host to an attacker,
     * and a merchant's logo renders on a page served to anonymous payers.
     */
    private static final Pattern IMAGE_DATA_URI = Pattern.compile(
        '(?i)^data:image/(?:png|jpeg|jpg|gif|webp);base64,[A-Za-z0-9+/=]+$'
    );

    // ------------------------------------------------------------------ entry point

    /**
     * Builds the surface for one configuration row. A null row is legal and yields the shipped
     * defaults, so a merchant who has never opened the Config Hub still gets a coherent checkout.
     */
    public static Surface build(Site_Configuration__c configuration) {
        Surface surface = new Surface();

        String ground = colourOrDefault(configuration == null ? null : configuration.Background_Color__c, DEFAULT_GROUND);
        String card = colourOrDefault(configuration == null ? null : configuration.Primary_Color__c, DEFAULT_CARD);
        String accent = colourOrDefault(configuration == null ? null : configuration.Accent_Color__c, DEFAULT_ACCENT);
        String muted = colourOrDefault(configuration == null ? null : configuration.Muted_Color__c, DEFAULT_MUTED);

        surface.theme.put(THEME_KEY_GROUND, ground);
        surface.theme.put(THEME_KEY_CARD, card);
        /*
         * Ink is read off the card, not copied from the ground. The two were one value once, which
         * worked only while the card was dark: a merchant who set a white card got white text on it
         * and a page that rendered as an empty box.
         */
        surface.theme.put(THEME_KEY_INK, PayForceColour.inkOn(card));
        surface.theme.put(THEME_KEY_PAGE_INK, PayForceColour.inkOn(ground));
        surface.theme.put(THEME_KEY_BTN_INK, PayForceColour.inkOn(accent));
        surface.theme.put(THEME_KEY_MUTED, muted);
        surface.theme.put(THEME_KEY_ACCENT, accent);
        surface.theme.put(THEME_KEY_FONT, fontStackFor(configuration == null ? null : configuration.Font_Family__c));

        surface.layout = (configuration == null || String.isBlank(configuration.Checkout_Layout__c))
            ? DEFAULT_LAYOUT
            : configuration.Checkout_Layout__c;

        surface.sectionOrder = resolveOrder(
            configuration == null ? null : configuration.Section_Order__c, SECTION_IDS
        );
        surface.rowOrder = resolveOrder(
            configuration == null ? null : configuration.Card_Row_Order__c, ROW_IDS
        );

        if (configuration == null) {
            surface.fontSize = DEFAULT_FONT_SIZE;
            surface.headingWeight = WEIGHT_BY_NAME.get('extrabold');
            surface.bodyWeight = WEIGHT_BY_NAME.get('regular');
            surface.logoPlacement = DEFAULT_ALIGNMENT;
            surface.footerAlignment = DEFAULT_ALIGNMENT;
            return surface;
        }

        // ---- chrome ---------------------------------------------------------------
        surface.logoUrl = webUrlOrNull(
            String.isNotBlank(configuration.Logo_Image_Data__c)
                ? configuration.Logo_Image_Data__c
                : configuration.Logo_URL__c
        );
        surface.showHeader = (configuration.Show_Portal_Branding__c == true);
        surface.headerText = configuration.Header_Text__c;
        surface.headerBackgroundColor = colourOrDefault(configuration.Header_Background_Color__c, ground);
        surface.headerTextColor = colourOrDefault(
            configuration.Header_Text_Color__c, PayForceColour.inkOn(colourOrDefault(configuration.Header_Background_Color__c, ground))
        );
        surface.logoPlacement = alignmentOrDefault(configuration.Logo_Placement__c);

        surface.showFooter = (configuration.Show_Footer__c == true);
        surface.showLogoInFooter = (configuration.Show_Logo_In_Footer__c == true);
        surface.footerText = configuration.Footer_Text__c;
        surface.footerBackgroundColor = colourOrDefault(configuration.Footer_Background_Color__c, ground);
        surface.footerTextColor = colourOrDefault(
            configuration.Footer_Text_Color__c, PayForceColour.inkOn(colourOrDefault(configuration.Footer_Background_Color__c, ground))
        );
        surface.copyrightText = configuration.Copyright_Text__c;
        surface.socialLinks = configuration.Social_Links__c;
        surface.footerAlignment = alignmentOrDefault(configuration.Footer_Alignment__c);

        // ---- typography and ground ------------------------------------------------
        surface.backgroundImageUrl = webUrlOrNull(
            String.isNotBlank(configuration.Background_Image_Data__c)
                ? configuration.Background_Image_Data__c
                : configuration.Background_Image_URL__c
        );
        surface.fontSize = fontSizeOrDefault(configuration.Font_Size__c);
        surface.headingWeight = weightOrDefault(configuration.Heading_Weight__c, 'extrabold');
        surface.bodyWeight = weightOrDefault(configuration.Body_Weight__c, 'regular');

        return surface;
    }

    /**
     * The merchant's active logo alone, resolved the same way build() resolves one - uploaded data
     * URI first, then the hosted URL, both re-validated through webUrlOrNull - for a caller that
     * needs only the logo and not a full checkout surface. Used by the transaction receipt, which
     * has nothing else to do with the rest of a Site_Configuration__c row.
     */
    public static String logoUrlFor(Id merchantId) {
        if (merchantId == null) {
            return null;
        }
        List<Site_Configuration__c> rows = [
            SELECT Logo_URL__c, Logo_Image_Data__c
            FROM Site_Configuration__c
            WHERE Merchant__c = :merchantId AND Is_Active__c = TRUE
            ORDER BY LastModifiedDate DESC
            LIMIT 1
        ];
        if (rows.isEmpty()) {
            return null;
        }
        Site_Configuration__c configuration = rows[0];
        return webUrlOrNull(
            String.isNotBlank(configuration.Logo_Image_Data__c)
                ? configuration.Logo_Image_Data__c
                : configuration.Logo_URL__c
        );
    }

    /** The fields build() reads. Every caller selects exactly this, so none can forget one. */
    public static String selectClause() {
        return 'Id, Merchant__c, Background_Color__c, Primary_Color__c, Accent_Color__c, Muted_Color__c, ' +
            'Font_Family__c, Font_Size__c, Checkout_Layout__c, Is_Active__c, Logo_URL__c, ' +
            'Background_Image_URL__c, Heading_Weight__c, Body_Weight__c, Show_Portal_Branding__c, ' +
            'Header_Text__c, Header_Background_Color__c, Header_Text_Color__c, Logo_Placement__c, ' +
            'Show_Footer__c, Show_Logo_In_Footer__c, Footer_Text__c, Footer_Background_Color__c, ' +
            'Footer_Text_Color__c, Copyright_Text__c, Social_Links__c, Footer_Alignment__c, ' +
            'Section_Order__c, Card_Row_Order__c, Logo_Image_Data__c, Background_Image_Data__c';
    }

    // ------------------------------------------------------------------ ordering

    /**
     * Turns a stored "a,b,c" into a usable order.
     *
     * Forgiving in both directions on purpose. An id the running build does not know is dropped,
     * so a value written by a newer version cannot break an older page; and any known id the stored
     * value omits is appended in its shipped position, so a truncated or hand-edited field can
     * never make a row vanish from a live checkout. A blank value is simply the shipped order.
     */
    @TestVisible
    private static List<String> resolveOrder(String stored, List<String> known) {
        List<String> out = new List<String>();
        Set<String> seen = new Set<String>();
        Set<String> legal = new Set<String>(known);

        if (String.isNotBlank(stored)) {
            for (String part : stored.split(',')) {
                String id = part.trim().toLowerCase();
                if (legal.contains(id) && !seen.contains(id)) {
                    out.add(id);
                    seen.add(id);
                }
            }
        }
        for (String id : known) {
            if (!seen.contains(id)) {
                out.add(id);
            }
        }
        return out;
    }

    // ------------------------------------------------------------------ validation

    /**
     * Guards the inline-style write in the renderer. Anything that is not a bare hex literal - a
     * CSS function, a semicolon, a url(), an empty string - is thrown away for the fallback.
     */
    @TestVisible
    private static String colourOrDefault(String value, String fallback) {
        if (String.isBlank(value)) {
            return fallback;
        }
        String candidate = value.trim();
        return HEX_COLOUR.matcher(candidate).matches() ? candidate.toUpperCase() : fallback;
    }

    /**
     * A URL that is safe to put in an img src or a CSS url().
     *
     * http(s) only, and no quote, bracket or whitespace character, so the value cannot close the
     * url() it is written into and open something else. Anything failing that is dropped rather
     * than sanitised - a half-repaired URL is a worse outcome than no image.
     */
    @TestVisible
    private static String webUrlOrNull(String value) {
        if (String.isBlank(value)) {
            return null;
        }
        String candidate = value.trim();
        if (WEB_URL.matcher(candidate).matches()) {
            return candidate;
        }
        /*
         * An uploaded image arrives as a data URI, which is how the Config Hub has always stored
         * what a merchant uploads. Refusing it here would quietly drop every uploaded logo and
         * background from the checkout while the preview went on showing them.
         */
        return IMAGE_DATA_URI.matcher(candidate).matches() ? candidate : null;
    }

    /** Experience Cloud CSP blocks web fonts, so every family resolves to an installed stack. */
    private static String fontStackFor(String fontFamily) {
        if (String.isBlank(fontFamily)) {
            return SYSTEM_FONT_STACK;
        }
        String stack = FONT_STACK_BY_FAMILY.get(fontFamily.trim().toLowerCase());
        return (stack == null) ? SYSTEM_FONT_STACK : stack;
    }

    /** "15px" and "15" both mean fifteen. Anything outside a sane range is refused. */
    @TestVisible
    private static String fontSizeOrDefault(String value) {
        if (String.isBlank(value)) {
            return DEFAULT_FONT_SIZE;
        }
        String digits = value.trim().replaceAll('[^0-9]', '');
        if (String.isBlank(digits)) {
            return DEFAULT_FONT_SIZE;
        }
        Integer size = Integer.valueOf(digits);
        return (size >= 10 && size <= 24) ? String.valueOf(size) : DEFAULT_FONT_SIZE;
    }

    private static String weightOrDefault(String name, String fallbackName) {
        String weight = String.isBlank(name) ? null : WEIGHT_BY_NAME.get(name.trim().toLowerCase());
        return (weight == null) ? WEIGHT_BY_NAME.get(fallbackName) : weight;
    }

    private static String alignmentOrDefault(String value) {
        if (String.isBlank(value)) {
            return DEFAULT_ALIGNMENT;
        }
        String candidate = value.trim().capitalize();
        return ALIGNMENTS.contains(candidate) ? candidate : DEFAULT_ALIGNMENT;
    }
}