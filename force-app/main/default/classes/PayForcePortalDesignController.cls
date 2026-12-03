/**
 * PayForcePortalDesignController
 * ------------------------------
 * Backs the Portal Design step of the Configuration Hub: the branding, colour, typography, header
 * and footer of the customer-facing checkout, plus the live preview beside the form.
 *
 * WHY THE COLOUR VALIDATION MATTERS
 *   Every colour saved here is written by the checkout LWC straight into an inline style attribute
 *   as a CSS custom property. An unvalidated value is a CSS injection on a page served to
 *   unauthenticated payers, so nothing leaves this class until it matches a strict hex pattern.
 *   The same guard already exists in PayForceCheckoutController on the read path; this is the write
 *   path and it must be at least as strict.
 *
 * THEME TOKEN CONTRACT
 *   The themeTokens map uses exactly the keys ground, card, ink, muted, accent and font, matching
 *   PayForceCheckoutController.CheckoutContext.theme so the preview and the live checkout cannot
 *   drift apart. Field-to-token mapping:
 *       Background_Color__c -> ground AND ink   (the ivory is both the page and the text on the card)
 *       Primary_Color__c    -> card
 *       Muted_Color__c      -> muted
 *       Accent_Color__c     -> accent
 *       Font_Family__c      -> font, resolved to a system stack
 *
 * FONT STACKS
 *   Experience Cloud blocks Google Fonts under its default CSP, so every family resolves to a stack
 *   of faces already installed on the device. Adding a webfont means a static resource, not a link.
 *
 * Field API names were read from objects/Site_Configuration__c/fields/.
 */
public with sharing class PayForcePortalDesignController {
    private static final String HEX_PATTERN = '^#([0-9A-Fa-f]{3}|[0-9A-Fa-f]{6})$';

    private static final String SYSTEM_STACK = '-apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, Helvetica, Arial, sans-serif';

    private static final Map<String, String> FONT_STACKS = new Map<String, String>{
        'inter' => SYSTEM_STACK,
        'manrope' => SYSTEM_STACK,
        'salesforce sans' => SYSTEM_STACK,
        'georgia' => 'Georgia, "Times New Roman", serif',
        'arial' => 'Arial, Helvetica, sans-serif',
        'helvetica' => 'Helvetica, Arial, sans-serif',
        'roboto' => 'Roboto, Arial, sans-serif'
    };

    // The shipped default, and what resetPortalDesign restores.
    /*
     * The shipped default: a white page, a white card, black text. A checkout is somebody else's
     * brand for the length of one payment, so the thing it ships as should be the plainest
     * surface available rather than a decision the merchant has to undo.
     */
    private static final String INVERTED_GROUND = '#FFFFFF';
    private static final String INVERTED_CARD = '#FFFFFF';
    private static final String INVERTED_ACCENT = '#0176D3';
    private static final String INVERTED_MUTED = '#6B7280';

    // ------------------------------------------------------------------ wrappers

    public class PortalDesign {
        @AuraEnabled public Id recordId;
        @AuraEnabled public Id merchantId;
        @AuraEnabled public String configurationName;
        @AuraEnabled public String siteName;
        @AuraEnabled public String siteUrl;
        @AuraEnabled public String experienceSiteName;
        @AuraEnabled public String logoUrl;
        @AuraEnabled public String theme;
        @AuraEnabled public String backgroundColor;
        @AuraEnabled public String backgroundImageUrl;
        @AuraEnabled public String primaryColor;
        @AuraEnabled public String accentColor;
        @AuraEnabled public String mutedColor;
        @AuraEnabled public String headerContent;
        @AuraEnabled public String footerContent;
        @AuraEnabled public String fontFamily;
        @AuraEnabled public String fontSize;
        @AuraEnabled public String checkoutLayout;
        @AuraEnabled public Boolean guestAccessEnabled;
        @AuraEnabled public Boolean communityAccessEnabled;
        @AuraEnabled public Boolean isActive;

        // Portal chrome, added to match the prototype's Portal Design step.
        @AuraEnabled public String themeMode;
        @AuraEnabled public String headingWeight;
        @AuraEnabled public String bodyWeight;
        @AuraEnabled public String headerBackgroundColor;
        @AuraEnabled public String headerTextColor;
        @AuraEnabled public String headerText;
        @AuraEnabled public String logoPlacement;
        @AuraEnabled public String navigationAppearance;
        @AuraEnabled public Boolean showPortalBranding;
        @AuraEnabled public Boolean showFooter;
        @AuraEnabled public String footerBackgroundColor;
        @AuraEnabled public String footerTextColor;
        @AuraEnabled public String footerText;
        @AuraEnabled public Boolean showLogoInFooter;
        @AuraEnabled public String copyrightText;
        @AuraEnabled public String socialLinks;
        @AuraEnabled public String footerAlignment;

        /**
         * The arrangement a merchant dragged out in the Live Portal preview, as comma separated
         * ids: sectionOrder over the top-level blocks, cardRowOrder over the rows in the payment
         * card. Persisted so the checkout page can render in the same order the preview showed -
         * before these existed the dragging was a local nicety no payer ever saw.
         */
        @AuraEnabled public String sectionOrder;
        @AuraEnabled public String cardRowOrder;

        @AuraEnabled public Map<String, String> themeTokens;
    }

    public class ThemePreset {
        @AuraEnabled public String id;
        @AuraEnabled public String label;
        @AuraEnabled public String description;
        @AuraEnabled public String ground;
        @AuraEnabled public String card;
        @AuraEnabled public String ink;
        @AuraEnabled public String muted;
        @AuraEnabled public String accent;

        private ThemePreset(String id, String label, String description, String ground, String card, String ink, String muted, String accent) {
            this.id = id;
            this.label = label;
            this.description = description;
            this.ground = ground;
            this.card = card;
            this.ink = ink;
            this.muted = muted;
            this.accent = accent;
        }
    }

    // ------------------------------------------------------------------ read

    @AuraEnabled(cacheable=true)
    public static PortalDesign getPortalDesign(Id merchantId) {
        try {
            Site_Configuration__c cfg = loadConfiguration(merchantId);
            return toDesign(cfg, merchantId);
        } catch (Exception e) {
            throw asUserError(e, 'The portal design could not be loaded.');
        }
    }

    @AuraEnabled(cacheable=true)
    public static List<ThemePreset> getThemePresets() {
        return new List<ThemePreset>{
            new ThemePreset(
                'default', 'GatewayForce Default', 'The Lightning palette. No brand decisions required.',
                '#F4F5F7', '#FFFFFF', '#16171A', '#706E6B', '#0176D3'
            ),
            new ThemePreset(
                'professional', 'Professional', 'Cool slate on near-white. Reads as corporate finance.',
                '#F8FAFC', '#FFFFFF', '#0F172A', '#64748B', '#1D4ED8'
            ),
            new ThemePreset(
                'light', 'Light', 'Pure white throughout, with the accent doing all the work.',
                '#FFFFFF', '#FFFFFF', '#1A1A1A', '#767676', '#0176D3'
            ),
            new ThemePreset(
                'dark', 'Dark', 'Navy ground with a sky accent. The payer-facing Inverted theme.',
                '#0E1526', '#16203A', '#EEF2F9', '#8FA3C4', '#9CD5FF'
            ),
            new ThemePreset(
                'modern', 'Modern', 'Warm plum with a rose accent. Reads as a product, not a tool.',
                '#FAF6FA', '#FFFFFF', '#241A28', '#7A6C80', '#8A3F6B'
            )
        };
    }

    // ------------------------------------------------------------------ write

    /**
     * Saves the portal design.
     *
     * Takes JSON rather than a PortalDesign because Aura will not bind a parameter of this shape:
     * the request failed inside the framework before the method body ran, which reaches the
     * browser as a bare "internal server error" with nothing in the debug log but a code unit
     * that started and finished. Deserialising it here is the same work with a readable failure.
     */
    @AuraEnabled
    public static PortalDesign savePortalDesign(String designJson) {
        if (String.isBlank(designJson)) {
            throw new AuraHandledException('There is nothing to save.');
        }
        PortalDesign design;
        try {
            design = (PortalDesign) JSON.deserialize(designJson, PortalDesign.class);
        } catch (Exception e) {
            throw new AuraHandledException('The design could not be read: ' + e.getMessage());
        }
        if (design == null) {
            throw new AuraHandledException('There is nothing to save.');
        }
        try {
            validateHex(design.backgroundColor, 'Background colour');
            validateHex(design.primaryColor, 'Primary colour');
            validateHex(design.accentColor, 'Accent colour');
            validateHex(design.mutedColor, 'Muted colour');
            validateHexOptional(design.headerBackgroundColor, 'Header background colour');
            validateHexOptional(design.headerTextColor, 'Header text colour');
            validateHexOptional(design.footerBackgroundColor, 'Footer background colour');
            validateHexOptional(design.footerTextColor, 'Footer text colour');

            Site_Configuration__c cfg = (design.recordId == null)
                ? new Site_Configuration__c(Merchant__c = design.merchantId)
                : new Site_Configuration__c(Id = design.recordId);

            cfg.Name = String.isBlank(design.configurationName) ? 'Checkout Design' : design.configurationName;
            cfg.Site_Name__c = design.siteName;
            cfg.Site_URL__c = design.siteUrl;
            cfg.Experience_Site_Name__c = design.experienceSiteName;
            applyImage(cfg, 'logo', design.logoUrl);
            cfg.Theme__c = String.isBlank(design.theme) ? 'Custom' : design.theme;
            cfg.Background_Color__c = design.backgroundColor;
            applyImage(cfg, 'background', design.backgroundImageUrl);
            cfg.Primary_Color__c = design.primaryColor;
            cfg.Accent_Color__c = design.accentColor;
            cfg.Muted_Color__c = design.mutedColor;
            cfg.Header_Content__c = design.headerContent;
            cfg.Footer_Content__c = design.footerContent;
            cfg.Font_Family__c = design.fontFamily;
            cfg.Font_Size__c = design.fontSize;
            cfg.Checkout_Layout__c = design.checkoutLayout;
            cfg.Theme_Mode__c = design.themeMode;
            cfg.Heading_Weight__c = design.headingWeight;
            cfg.Body_Weight__c = design.bodyWeight;
            cfg.Header_Background_Color__c = design.headerBackgroundColor;
            cfg.Header_Text_Color__c = design.headerTextColor;
            cfg.Header_Text__c = design.headerText;
            cfg.Logo_Placement__c = design.logoPlacement;
            cfg.Navigation_Appearance__c = design.navigationAppearance;
            cfg.Show_Portal_Branding__c = design.showPortalBranding == true;
            cfg.Show_Footer__c = design.showFooter == true;
            cfg.Footer_Background_Color__c = design.footerBackgroundColor;
            cfg.Footer_Text_Color__c = design.footerTextColor;
            cfg.Footer_Text__c = design.footerText;
            cfg.Show_Logo_In_Footer__c = design.showLogoInFooter == true;
            cfg.Copyright_Text__c = design.copyrightText;
            cfg.Social_Links__c = design.socialLinks;
            cfg.Footer_Alignment__c = design.footerAlignment;
            cfg.Section_Order__c = design.sectionOrder;
            cfg.Card_Row_Order__c = design.cardRowOrder;
            cfg.Guest_Access_Enabled__c = design.guestAccessEnabled == true;
            cfg.Community_Access_Enabled__c = design.communityAccessEnabled == true;
            cfg.Is_Active__c = design.isActive == null ? true : design.isActive;

            upsert cfg;

            PayForceAuditLogger.log(
                'Update', cfg.Id, 'Site_Configuration__c',
                'Portal design saved for merchant ' + design.merchantId
            );

            return toDesign(loadById(cfg.Id), design.merchantId);
        } catch (AuraHandledException e) {
            throw e;
        } catch (Exception e) {
            throw asUserError(e, 'The portal design could not be saved.');
        }
    }

    @AuraEnabled
    public static PortalDesign resetPortalDesign(Id merchantId) {
        try {
            Site_Configuration__c cfg = loadConfiguration(merchantId);
            if (cfg == null) {
                cfg = new Site_Configuration__c(Name = 'Checkout Design', Merchant__c = merchantId, Is_Active__c = true);
            }
            cfg.Theme__c = 'Custom';
            cfg.Background_Color__c = INVERTED_GROUND;
            cfg.Primary_Color__c = INVERTED_CARD;
            cfg.Accent_Color__c = INVERTED_ACCENT;
            cfg.Muted_Color__c = INVERTED_MUTED;
            cfg.Font_Family__c = 'Inter';
            cfg.Font_Size__c = 'Medium';
            cfg.Checkout_Layout__c = 'Single Card';
            cfg.Background_Image_URL__c = null;
            upsert cfg;

            PayForceAuditLogger.log('Update', cfg.Id, 'Site_Configuration__c', 'Portal design reset to the shipped default.');
            return toDesign(loadById(cfg.Id), merchantId);
        } catch (Exception e) {
            throw asUserError(e, 'The portal design could not be reset.');
        }
    }

    // ------------------------------------------------------------------ helpers

    private static Site_Configuration__c loadConfiguration(Id merchantId) {
        if (merchantId == null) {
            return null;
        }
        List<Site_Configuration__c> rows = [
            SELECT Id, Name, Merchant__c, Site_Name__c, Site_URL__c, Experience_Site_Name__c, Logo_URL__c,
                   Theme__c, Background_Color__c, Background_Image_URL__c, Primary_Color__c, Accent_Color__c,
                   Muted_Color__c, Header_Content__c, Footer_Content__c, Font_Family__c, Font_Size__c,
                   Checkout_Layout__c, Guest_Access_Enabled__c, Community_Access_Enabled__c, Is_Active__c,
                   Theme_Mode__c, Heading_Weight__c, Body_Weight__c, Header_Background_Color__c,
                   Header_Text_Color__c, Header_Text__c, Logo_Placement__c, Navigation_Appearance__c,
                   Show_Portal_Branding__c, Show_Footer__c, Footer_Background_Color__c, Footer_Text_Color__c,
                   Footer_Text__c, Show_Logo_In_Footer__c, Copyright_Text__c, Social_Links__c, Footer_Alignment__c,
                   Section_Order__c, Card_Row_Order__c, Logo_Image_Data__c, Background_Image_Data__c
            FROM Site_Configuration__c
            WHERE Merchant__c = :merchantId AND Is_Active__c = TRUE
            WITH USER_MODE
            ORDER BY LastModifiedDate DESC
            LIMIT 1
        ];
        return rows.isEmpty() ? null : rows[0];
    }

    private static Site_Configuration__c loadById(Id configId) {
        List<Site_Configuration__c> rows = [
            SELECT Id, Name, Merchant__c, Site_Name__c, Site_URL__c, Experience_Site_Name__c, Logo_URL__c,
                   Theme__c, Background_Color__c, Background_Image_URL__c, Primary_Color__c, Accent_Color__c,
                   Muted_Color__c, Header_Content__c, Footer_Content__c, Font_Family__c, Font_Size__c,
                   Checkout_Layout__c, Guest_Access_Enabled__c, Community_Access_Enabled__c, Is_Active__c,
                   Theme_Mode__c, Heading_Weight__c, Body_Weight__c, Header_Background_Color__c,
                   Header_Text_Color__c, Header_Text__c, Logo_Placement__c, Navigation_Appearance__c,
                   Show_Portal_Branding__c, Show_Footer__c, Footer_Background_Color__c, Footer_Text_Color__c,
                   Footer_Text__c, Show_Logo_In_Footer__c, Copyright_Text__c, Social_Links__c, Footer_Alignment__c,
                   Section_Order__c, Card_Row_Order__c, Logo_Image_Data__c, Background_Image_Data__c
            FROM Site_Configuration__c
            WHERE Id = :configId
            WITH USER_MODE
            LIMIT 1
        ];
        return rows.isEmpty() ? null : rows[0];
    }

    /** A merchant with no configuration still gets a usable design object, carrying the Inverted default. */
    private static PortalDesign toDesign(Site_Configuration__c cfg, Id merchantId) {
        PortalDesign d = new PortalDesign();
        d.merchantId = merchantId;

        if (cfg == null) {
            d.configurationName = 'Checkout Design';
            d.theme = 'Custom';
            d.backgroundColor = INVERTED_GROUND;
            d.primaryColor = INVERTED_CARD;
            d.accentColor = INVERTED_ACCENT;
            d.mutedColor = INVERTED_MUTED;
            d.fontFamily = 'Inter';
            d.fontSize = 'Medium';
            d.checkoutLayout = 'Single Card';
            d.guestAccessEnabled = true;
            d.communityAccessEnabled = true;
            d.isActive = true;
            d.themeMode = 'Light';
            d.headingWeight = 'Bold';
            d.bodyWeight = 'Regular';
            d.logoPlacement = 'Center';
            d.navigationAppearance = 'Minimal';
            d.footerAlignment = 'Center';
            d.showPortalBranding = true;
            d.showFooter = true;
            d.showLogoInFooter = false;
        } else {
            d.recordId = cfg.Id;
            d.merchantId = cfg.Merchant__c == null ? merchantId : cfg.Merchant__c;
            d.configurationName = cfg.Name;
            d.siteName = cfg.Site_Name__c;
            d.siteUrl = cfg.Site_URL__c;
            d.experienceSiteName = cfg.Experience_Site_Name__c;
            d.logoUrl = String.isNotBlank(cfg.Logo_Image_Data__c) ? cfg.Logo_Image_Data__c : cfg.Logo_URL__c;
            d.theme = cfg.Theme__c;
            d.backgroundColor = safeHex(cfg.Background_Color__c, INVERTED_GROUND);
            d.backgroundImageUrl = String.isNotBlank(cfg.Background_Image_Data__c)
                ? cfg.Background_Image_Data__c
                : cfg.Background_Image_URL__c;
            d.primaryColor = safeHex(cfg.Primary_Color__c, INVERTED_CARD);
            d.accentColor = safeHex(cfg.Accent_Color__c, INVERTED_ACCENT);
            d.mutedColor = safeHex(cfg.Muted_Color__c, INVERTED_MUTED);
            d.headerContent = cfg.Header_Content__c;
            d.footerContent = cfg.Footer_Content__c;
            d.fontFamily = cfg.Font_Family__c;
            d.fontSize = cfg.Font_Size__c;
            d.checkoutLayout = cfg.Checkout_Layout__c;
            d.guestAccessEnabled = cfg.Guest_Access_Enabled__c;
            d.communityAccessEnabled = cfg.Community_Access_Enabled__c;
            d.isActive = cfg.Is_Active__c;
            d.themeMode = cfg.Theme_Mode__c;
            d.headingWeight = cfg.Heading_Weight__c;
            d.bodyWeight = cfg.Body_Weight__c;
            d.headerBackgroundColor = cfg.Header_Background_Color__c;
            d.headerTextColor = cfg.Header_Text_Color__c;
            d.headerText = cfg.Header_Text__c;
            d.sectionOrder = cfg.Section_Order__c;
            d.cardRowOrder = cfg.Card_Row_Order__c;
            d.logoPlacement = cfg.Logo_Placement__c;
            d.navigationAppearance = cfg.Navigation_Appearance__c;
            d.showPortalBranding = cfg.Show_Portal_Branding__c;
            d.showFooter = cfg.Show_Footer__c;
            d.footerBackgroundColor = cfg.Footer_Background_Color__c;
            d.footerTextColor = cfg.Footer_Text_Color__c;
            d.footerText = cfg.Footer_Text__c;
            d.showLogoInFooter = cfg.Show_Logo_In_Footer__c;
            d.copyrightText = cfg.Copyright_Text__c;
            d.socialLinks = cfg.Social_Links__c;
            d.footerAlignment = cfg.Footer_Alignment__c;
        }

        d.themeTokens = new Map<String, String>{
            'ground' => d.backgroundColor,
            'card' => d.primaryColor,
            /* Off the card it sits on. This used to be the background, which went white on white. */
            'ink' => PayForceColour.inkOn(d.primaryColor),
            'muted' => d.mutedColor,
            'accent' => d.accentColor,
            'font' => fontStackFor(d.fontFamily)
        };
        return d;
    }

    @TestVisible
    private static String fontStackFor(String family) {
        if (String.isBlank(family)) {
            return SYSTEM_STACK;
        }
        String stack = FONT_STACKS.get(family.trim().toLowerCase());
        return stack == null ? SYSTEM_STACK : stack;
    }

    /** A stored value that is not a clean hex never reaches the client; the default takes its place. */
    @TestVisible
    private static String safeHex(String value, String fallback) {
        return (String.isNotBlank(value) && Pattern.matches(HEX_PATTERN, value.trim())) ? value.trim() : fallback;
    }

    /** Same guard, but a blank value is allowed: these four fields are optional. */
    private static void validateHexOptional(String value, String label) {
        if (String.isBlank(value)) {
            return;
        }
        validateHex(value, label);
    }

    private static void validateHex(String value, String label) {
        if (String.isBlank(value) || !Pattern.matches(HEX_PATTERN, value.trim())) {
            throw new AuraHandledException(label + ' must be a hex colour such as #355872.');
        }
    }

    /**
     * Turns an internal failure into something the admin on screen can act on.
     *
     * THE CAUSE IS INCLUDED, DELIBERATELY.
     *   This used to report the bare userMessage and log the real exception, so "The portal design
     *   could not be saved." was the entire story an admin got - no field, no reason, nothing to do
     *   next but guess. That is the right posture on a payer-facing checkout, where a stack trace
     *   tells a stranger about our internals; it is the wrong one here. The Config Hub is reachable
     *   only by staff who administer this org, and the causes are things only they can fix: a field
     *   they cannot edit, a validation rule, a picklist value that is no longer valid.
     *
     *   The message is still bounded and scrubbed rather than passed through raw, because a DML
     *   exception can be long and can quote record data back.
     */

    /**
     * Puts an image where it can actually be stored.
     *
     * The Config Hub's uploader reads a file with FileReader.readAsDataURL, which produces a data
     * URI thousands of characters long. Logo_URL__c and Background_Image_URL__c are Url fields and
     * cap at 255, so an upload could never be saved through them - the DML failed and the admin got
     * "The portal design could not be saved." with nothing to act on. That is what these two
     * companion Long Text Area fields exist for.
     *
     * Exactly one of the pair holds a value at a time. Writing both would leave the checkout
     * choosing between two images, and clearing the other is what makes "remove" work.
     */
    private static void applyImage(Site_Configuration__c cfg, String slot, String value) {
        Boolean isData = String.isNotBlank(value) && value.trim().toLowerCase().startsWith('data:');
        String url = isData ? null : value;
        String data = isData ? value.trim() : null;

        if (slot == 'logo') {
            cfg.Logo_URL__c = url;
            cfg.Logo_Image_Data__c = data;
        } else {
            cfg.Background_Image_URL__c = url;
            cfg.Background_Image_Data__c = data;
        }
    }

    private static AuraHandledException asUserError(Exception e, String userMessage) {
        System.debug(LoggingLevel.ERROR, 'PayForcePortalDesignController: ' + e.getTypeName() + ' - ' + e.getMessage());

        String cause = (e == null) ? null : e.getMessage();
        if (String.isNotBlank(cause)) {
            cause = cause.replaceAll('\\s+', ' ').trim();
            if (cause.length() > CAUSE_MAX_LENGTH) {
                cause = cause.substring(0, CAUSE_MAX_LENGTH) + '…';
            }
        }

        String full = String.isBlank(cause) ? userMessage : userMessage + ' ' + cause;
        AuraHandledException ex = new AuraHandledException(full);
        ex.setMessage(full);
        return ex;
    }

    /** Long enough to carry a DML message and its field name; short enough not to be a payload. */
    private static final Integer CAUSE_MAX_LENGTH = 400;
}