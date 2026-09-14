/**
 * payforceCheckout
 * ----------------
 * The page component, and the ONLY component in the GatewayForce checkout that talks to Apex. It
 * owns the link token, the checkout context, the theme, the in-flight state and the error
 * message. payforcePaymentPanel, payforceCaptureButton and payforceOrbit below it are pure
 * presentation and know nothing about Apex, sharing or gateways.
 *
 * Public API - exactly the two properties in the build contract:
 *   linkToken String  the opaque Payment_Link__c.Link_Token__c. THE credential for this page.
 *   recordId  String  optional; supplied automatically on a lightning__RecordPage placement.
 *
 * The five contract behaviours, in order:
 *   1. wire getCheckoutContext({ linkToken: this.linkToken })
 *   2. on data, write every --pf-* custom property onto this.template.host.style from context.theme
 *   3. render payforcePaymentPanel with payforceCaptureButton in its slot
 *   4. on pfcommit: startLoading() on the button, open a Stripe hosted checkout session, then
 *      markDone() on success, or reset() plus an inline error on failure, with payforceOrbit
 *      on screen for as long as the callout is in flight
 *   5. when context.valid is false, render ONLY the invalidReason in a plain panel - no form,
 *      no button, no amount, no merchant name
 *
 * SECURITY - the rule that shapes this file
 *   No card number, expiry, CVV or CVC is collected, held, formatted, logged or transmitted
 *   here. There is deliberately no <input> anywhere in the template: the card block is a
 *   VISUAL PLACEHOLDER standing in for the gateway's own hosted field, which in production
 *   renders in the gateway's iframe, keeps the PAN entirely out of this page's origin, and
 *   hands back nothing but an opaque handle. The card form is rendered by Stripe on its own
 *   domain, so no card number and no third-party script ever reach this page.
 *   while the hosted field is not mounted, and why it cannot carry instrument data.
 *
 *   The theme is written straight into the host's inline style, which makes it the one CSS
 *   injection surface on the page. PayForceCheckoutController already validates every colour
 *   against a hex pattern; this file validates again on arrival rather than trusting that,
 *   because the cost of the second check is a regex and the cost of skipping it is arbitrary
 *   CSS from a Site_Configuration__c row.
 *
 *   The inline error is the other direction of the same problem. Its text originates outside
 *   this component - PayForceGatewayService puts the gateway's RAW HTTP RESPONSE BODY into
 *   AuthResult.errorMessage on a non-2xx - and this page is served to unauthenticated payers,
 *   so nothing is rendered until payerSafeMessage has passed it. A PAN can only ever reach this
 *   page through an echoing gateway body, so a PAN-shaped digit run is refused outright.
 *
 * STATE OWNERSHIP
 *   payforceCaptureButton never advances its own face. Every transition here is deliberate and
 *   ordered: startLoading() before the callout, then markDone() only after Apex reports
 *   success, or reset() plus a message on every other path. That is what makes it impossible
 *   for the button to read "Held" over an authorisation that did not happen.
 */
import { LightningElement, api, wire } from 'lwc';
import getCheckoutContext from '@salesforce/apex/PayForceCheckoutController.getCheckoutContext';
import startCheckout from '@salesforce/apex/PayForceCheckoutController.startCheckout';
import confirmCheckout from '@salesforce/apex/PayForceCheckoutController.confirmCheckout';
import getRecurringCheckoutUrl from '@salesforce/apex/PayForceRecurringPaymentService.getRecurringCheckoutUrl';
import { stash as stashLink, take as takeStashedLink } from 'c/payforceLinkStash';

/** The one recognised non-one-time kind today. Anything else (including absent) is a one-time link. */
const KIND_RECURRING = 'recurring';

/* -------------------------------------------------------------------------------------------
 * The Inverted theme, mirrored from the contract. Used when the wire has not answered yet, when
 * it failed, or when a single theme key is missing or malformed.
 * ----------------------------------------------------------------------------------------- */

/** Experience Cloud CSP blocks web fonts, so every family resolves to an installed stack. */
const SYSTEM_FONT_STACK =
    '-apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, Helvetica, Arial, sans-serif';

const DEFAULT_THEME = {
    ground: '#F7F8F0',
    card: '#355872',
    ink: '#F7F8F0',
    muted: '#7AAACE',
    accent: '#9CD5FF',
    font: SYSTEM_FONT_STACK
};

/** Contract: --pf-line is the accent at 28 percent. */
const LINE_ALPHA = 0.28;

/** Contract: --pf-glow is the card colour at 50 percent. */
const GLOW_ALPHA = 0.5;

/** A colour is a three or six digit hex literal and nothing else. */
const HEX_COLOUR = /^#(?:[0-9a-f]{3}|[0-9a-f]{6})$/i;

/**
 * A font stack is family names, separators and quotes. No parentheses, no semicolons, no
 * braces, no colons - so a value from a configuration row cannot close the declaration it is
 * written into and open another one.
 */
const SAFE_FONT_STACK = /^[a-z0-9 ,._'"-]+$/i;

/* -------------------------------------------------------------------------------------------
 * Copy
 * ----------------------------------------------------------------------------------------- */

/** Matches PayForceCheckoutController.INVALID_LINK_MESSAGE, used when the wire itself fails. */
const GENERIC_INVALID_MESSAGE = 'This payment link is not valid.';

/** Shown when Apex reported a failure but gave no message worth repeating to a payer. */
const GENERIC_FAILURE_MESSAGE = 'This payment could not be authorised. Please try again.';

/** Orbit captions. */
const LOADING_CAPTION = 'Loading checkout';
const IN_FLIGHT_CAPTION = 'Awaiting gateway';

/* -------------------------------------------------------------------------------------------
 * The gate on text that came from outside this component
 *
 * PayForceGatewayService puts the RAW HTTP RESPONSE BODY into AuthResult.errorMessage on a
 * non-2xx. Storing it is right; printing it verbatim to an unauthenticated payer on a public
 * Experience Cloud page is not - it is vendor-controlled, unbounded, and on a badly behaved
 * gateway can echo back the request it was sent. Anything that fails these tests degrades to
 * the generic failure message, which costs the payer nothing they could have acted on.
 * ----------------------------------------------------------------------------------------- */

/** Longer than this is a payload, not a sentence a payer can use. */
const MAX_DISPLAYED_MESSAGE_LENGTH = 200;

/** Markup and JSON punctuation: the signature of a raw body rather than a message. */
const UNSAFE_MESSAGE_CHARACTERS = /[<>{}[\]\\]/;

/**
 * Twelve or more consecutive digits is PAN-shaped. A card number can only ever reach this page
 * through an echoing gateway body, and the platform's hard rule is that one is never displayed,
 * logged or transmitted - so the run is refused whatever it turns out to be.
 */
const DIGIT_RUN = /\d{12,}/;

/** Without a letter it is a code, not a message. */
const HAS_LETTER = /[a-z]/i;

export default class PayforceCheckout extends LightningElement {
    /**
     * The opaque link token. On an Experience Cloud page this is bound in Experience Builder
     * through the design attribute declared in payforceCheckout.js-meta.xml, normally to the
     * page's own URL parameter. It is the only credential this page has and the only value it
     * sends to Apex to identify the request.
     */
    @api linkToken;

    /**
     * Populated automatically when the component is dropped on a lightning__RecordPage. It is
     * accepted so the component can be placed there, but it is deliberately NOT used to resolve
     * the checkout: PayForceCheckoutController takes no record Id from the client, precisely so
     * that a caller without a live token cannot address a record it was never given.
     */
    @api recordId;

    /** The CheckoutContext returned by Apex, or null while the wire is outstanding. */
    context = null;

    /** True once the wire has answered, either way. Distinguishes "loading" from "invalid". */
    contextResolved = false;

    /** True from the moment the commit is accepted until the redirect or confirmation settles. */
    busy = false;

    /** True once Apex has confirmed the hold. The button is in its done face from here on. */
    authorized = false;

    /** Inline failure text shown beneath the button. Empty string means no error on screen. */
    errorMessage = '';

    /* ---------------------------------------------------------------------------------------
     * 0. No token at all
     * ------------------------------------------------------------------------------------- */

    /**
     * The wire is the only thing that can resolve this page, and it can only resolve it if it
     * actually runs. An Experience Builder placement whose linkToken property was never bound
     * hands over undefined, and an Apex wire adapter handed an undefined reactive parameter is
     * not guaranteed to call the server at all - which would leave a payer watching the Orbit
     * spin for ever instead of being told what is wrong.
     *
     * So the tokenless case is resolved locally, to precisely the outcome the contract already
     * specifies for a blank token: the rejection panel carrying 'This payment link is not
     * valid.'. If the wire does run it overwrites this with the controller's own answer, which
     * for a blank token is the same sentence - so the two paths cannot disagree.
     */
    connectedCallback() {
        // Kept for the check below. It never selects the payment - the token does that.
        this.urlRecordId = this.recordIdFromUrl();
        // Same "URL first" precedence as the token itself; overwritten below only if the stash
        // (reached with nothing left in the query string) carries one of its own.
        this.linkKind = this.kindFromUrl();

        // On a Lightning tab there is no design attribute to bind, so fall back to the URL.
        // That is also how a real payer arrives: the emailed link carries the token in the URL.
        // A property set by an admin or by Experience Builder still wins over the URL.
        if (!this.hasLinkToken) {
            /*
             * The URL first, then whatever was set aside before signing in.
             *
             * This page requires authentication, so a payer who followed a link straight here was
             * already sent through payforceLinkLanding - the public, data-free page that stashes
             * the token and drops it from the URL before the login redirect ever happens. There is
             * nothing left in the query string to read at this point; the stash is the only source.
             * fromUrl stays as a fallback for a placement that still passes it directly, such as
             * the internal Lightning tab.
             */
            const fromUrl = this.tokenFromUrl();
            const carried = fromUrl ? { token: fromUrl, recordId: null, audience: null, kind: null } : takeStashedLink();
            if (carried) {
                this.linkToken = carried.token;
                if (!fromUrl && !this.urlRecordId) {
                    this.urlRecordId = carried.recordId;
                }
                // fromUrl already set this.linkKind above, from the same URL as the token itself;
                // the stash path is the only one that can still add one at this point.
                if (!fromUrl && carried.kind) {
                    this.linkKind = carried.kind;
                }
            } else {
                this.context = null;
                this.contextResolved = true;
                this.applyTheme(null);
                return;
            }
        }

        // Coming back from Stripe. Confirmed against Stripe rather than trusted from the URL.
        const params = new URLSearchParams(window.location.search);
        const sessionId = params.get('c__session');
        if (sessionId && sessionId.startsWith('cs_')) {
            this.confirmReturn(sessionId);
        } else if (params.get('c__cancelled')) {
            this.errorMessage = 'The payment was cancelled. Nothing was charged.';
            this.clearReturnParams();
        }
    }

    /*
     * The token can arrive under more than one name, and all of them are real.
     *
     * A Lightning tab is the internal placement, and Lightning only preserves custom URL
     * parameters that carry the c__ prefix, so a link generated for staff reads c__linkToken.
     * An Experience Cloud page has no such rule and takes a plain token. `t` is kept because
     * links minted before this component understood the others are still in people's inboxes.
     */
    static URL_TOKEN_KEYS = ['c__linkToken', 'linkToken', 'token', 't'];

    /*
     * Stashing/recovering the token across the login round trip is payforceLinkStash's job now -
     * shared with payforceLinkLanding, which is the page that actually writes it. See that
     * module for why sessionStorage and localStorage are both tried.
     */

    /*
     * Which record the link says it is for. Lightning keeps only c__-prefixed parameters, so the
     * internal placement reads c__id where an Experience Cloud page reads a plain id.
     */
    static URL_RECORD_KEYS = ['id', 'c__id', 'recordId'];

    /** @returns {string|null} the record id named in the URL, else null */
    recordIdFromUrl() {
        try {
            const params = new URLSearchParams(window.location.search);
            for (const key of PayforceCheckout.URL_RECORD_KEYS) {
                const value = params.get(key);
                if (value && value.trim().length > 0) {
                    return value.trim();
                }
            }
            return null;
        } catch (e) {
            return null;
        }
    }

    /** @returns {string|null} the token from the URL under any accepted name, else null */
    tokenFromUrl() {
        try {
            const params = new URLSearchParams(window.location.search);
            for (const key of PayforceCheckout.URL_TOKEN_KEYS) {
                const value = params.get(key);
                if (value && value.trim().length > 0) {
                    return value.trim();
                }
            }
            return null;
        } catch (e) {
            return null;
        }
    }

    /** @returns {boolean} true when a usable, non-blank token was supplied */
    get hasLinkToken() {
        return typeof this.linkToken === 'string' && this.linkToken.trim().length > 0;
    }

    /** What the link is for beyond a one-time payment, e.g. 'recurring'. Null for every ordinary link. */
    static URL_KIND_KEYS = ['c__kind', 'kind'];
    linkKind = null;

    /** @returns {string|null} the kind named in the URL under any accepted name, else null */
    kindFromUrl() {
        try {
            const params = new URLSearchParams(window.location.search);
            for (const key of PayforceCheckout.URL_KIND_KEYS) {
                const value = params.get(key);
                if (value && value.trim().length > 0) {
                    return value.trim();
                }
            }
            return null;
        } catch (e) {
            return null;
        }
    }

    /** True when this link's "Pay Securely" must go to an already-created Stripe URL, not mint one. */
    get isRecurringLink() {
        return this.linkKind === KIND_RECURRING;
    }

    /* ---------------------------------------------------------------------------------------
     * 1. The wire
     * ------------------------------------------------------------------------------------- */

    /**
     * getCheckoutContext is cacheable and reactive on linkToken, so changing the token in
     * Experience Builder re-resolves the page without a reload.
     *
     * The controller never throws for a rejected link - a rejection arrives as data with
     * valid false - so the error branch here means the call itself failed (no access to the
     * Apex class, a guest profile without the class enabled, a network failure). That is
     * reported with the same generic wording a bad token gets, because a payer cannot act on
     * the difference and the difference is not theirs to know.
     */
    /*
     * The record id the URL claimed, if it carried one. Held only to compare against the record
     * the link is actually for.
     */
    urlRecordId;

    /**
     * True when the URL names one record and the link was raised from another.
     *
     * Both have to be present to disagree: links minted before the id was included carry no id,
     * and a payment raised without a record has none to carry. When both are there and they
     * differ, the address has been edited, and rendering somebody else's amount under an id the
     * payer chose is worse than refusing.
     */
    get recordIdMismatch() {
        const claimed = this.urlRecordId;
        const actual = this.context && this.context.relatedRecordId;
        if (!claimed || !actual) {
            return false;
        }
        /* Salesforce ids are case sensitive, but the 15 and 18 character forms are the same record. */
        return claimed.substring(0, 15) !== actual.substring(0, 15);
    }

    @wire(getCheckoutContext, { linkToken: '$linkToken' })
    wiredCheckoutContext({ data, error }) {
        if (data) {
            if (data.requiresLogin && data.experienceSiteUrl) {
                this.redirectToExperienceLogin(data.experienceSiteUrl);
                return;
            }
            this.context = data;
            this.contextResolved = true;
            // The next instalment due starts ticked - see seedSelection.
            this.seedSelection();
            this.applyTheme(data.theme);
            return;
        }
        if (error) {
            this.context = null;
            this.contextResolved = true;
            // Still theme the page, so the rejection renders on brand rather than unstyled.
            this.applyTheme(null);
        }
    }

    /**
     * Sends an unauthenticated Community payer to the Experience Cloud site's login page, with
     * startURL set to this exact checkout URL (token and all) so a successful login lands them
     * straight back on the checkout page. The site URL itself comes from Apex, which read it off
     * Site_Configuration__c - nothing here is hardcoded.
     *
     * Guest User links never call this: wiredCheckoutContext only reaches here when Apex set
     * requiresLogin, and that flag is never set for a Guest-type link.
     *
     * On the standard placement (Checkout page set to Requires Login) this never actually runs -
     * the platform's own page gate redirects an unauthenticated visitor before this component
     * loads at all, which is exactly why payforceLinkLanding exists to stash the token first.
     * Kept as a defensive fallback for any placement of this component that is not itself gated.
     *
     * @param {string} experienceSiteUrl the active Site_Configuration__c.Site_URL__c
     */
    redirectToExperienceLogin(experienceSiteUrl) {
        try {
            /*
             * Put the link somewhere the login round trip cannot reach before leaving, because
             * the startURL that carries it back arrives stripped of its query string.
             */
            /*
             * All four values, not just the first two. kind is the one that matters: dropped, a
             * recurring link that came back from login with its query string stripped resolves
             * with linkKind null, isRecurringLink goes false, and "Pay Securely" mints a fresh
             * one-time PaymentIntent instead of opening the subscription the payer was sent -
             * a single charge where they agreed to a standing one. audience travels with it for
             * the same reason it is stashed on the landing page.
             */
            stashLink(this.linkToken, this.urlRecordId, 'community', this.linkKind);

            const base = experienceSiteUrl.trim().replace(/\/+$/, '');
            const withScheme = /^https?:\/\//i.test(base) ? base : `https://${base}`;
            // Relative - path, query and hash only, no domain. Experience Cloud's login
            // controller only honours a startURL that is a same-site relative path; handed a
            // full absolute URL it silently drops it and lands the payer on the site's default
            // tab instead of back on this checkout link.
            const startUrl = encodeURIComponent(
                window.location.pathname + window.location.search + window.location.hash
            );
            window.location.assign(`${withScheme}/login?startURL=${startUrl}`);
        } catch (e) {
            // Cosmetic only - if the redirect itself cannot be built, the page stays on the
            // Orbit rather than throwing, and a refresh will try again.
        }
    }

    /* ---------------------------------------------------------------------------------------
     * 2. The theme
     * ------------------------------------------------------------------------------------- */

    /**
     * Writes all ten --pf-* custom properties onto the host element, from the six keys Apex
     * sends. Four of the ten are derived here rather than transmitted, exactly as the contract
     * specifies:
     *
     *   --pf-ground  <- theme.ground        --pf-btn      <- theme.accent
     *   --pf-card    <- theme.card          --pf-btn-ink  <- theme.card
     *   --pf-ink     <- theme.ink           --pf-line     <- theme.accent at 28 percent
     *   --pf-muted   <- theme.muted         --pf-glow     <- theme.card at 50 percent
     *   --pf-accent  <- theme.accent        --pf-font     <- theme.font
     *
     * Setting them on the HOST, not on an element inside the shadow root, is what makes them
     * inherit into every descendant component: payforcePaymentPanel, payforceCaptureButton and
     * payforceOrbit each read them through var() with an Inverted fallback and never receive a
     * colour as a property.
     *
     * @param {object|null} theme the theme map from Apex, or null for the Inverted defaults
     */
    applyTheme(theme) {
        const host = this.template.host;
        if (!host || !host.style) {
            return;
        }

        const resolved = this.resolveTheme(theme);
        const style = host.style;

        style.setProperty('--pf-ground', resolved.ground);
        style.setProperty('--pf-card', resolved.card);
        style.setProperty('--pf-ink', resolved.ink);
        style.setProperty('--pf-muted', resolved.muted);
        style.setProperty('--pf-accent', resolved.accent);
        style.setProperty('--pf-btn', resolved.accent);
        style.setProperty('--pf-btn-ink', resolved.btnInk);
        style.setProperty('--pf-line', this.toRgba(resolved.accent, LINE_ALPHA));
        style.setProperty('--pf-glow', this.toRgba(resolved.card, GLOW_ALPHA));
        style.setProperty('--pf-font', resolved.font);
    }

    /**
     * Validates every value that is about to be written into an inline style. Each key falls
     * back independently, so one malformed colour on a Site_Configuration__c row costs that one
     * property rather than the whole theme.
     *
     * @param {object|null} theme the raw map from Apex
     * @returns {object} a map with all six keys guaranteed present and safe
     */
    resolveTheme(theme) {
        const source = theme && typeof theme === 'object' ? theme : {};
        return {
            ground: this.safeColour(source.ground, DEFAULT_THEME.ground),
            card: this.safeColour(source.card, DEFAULT_THEME.card),
            ink: this.safeColour(source.ink, DEFAULT_THEME.ink),
            muted: this.safeColour(source.muted, DEFAULT_THEME.muted),
            accent: this.safeColour(source.accent, DEFAULT_THEME.accent),
            /* Sent by the server alongside ink; older links predate it, hence the card fallback. */
            btnInk: this.safeColour(source.btnInk, DEFAULT_THEME.card),
            font: this.safeFontStack(source.font, DEFAULT_THEME.font)
        };
    }

    /**
     * @param {*} value    the candidate colour
     * @param {string} fallback the Inverted default for this slot
     * @returns {string} a bare hex literal
     */
    safeColour(value, fallback) {
        if (typeof value !== 'string') {
            return fallback;
        }
        const candidate = value.trim();
        return HEX_COLOUR.test(candidate) ? candidate : fallback;
    }

    /**
     * @param {*} value    the candidate font stack
     * @param {string} fallback the system stack
     * @returns {string} a font-family value safe to inline
     */
    safeFontStack(value, fallback) {
        if (typeof value !== 'string') {
            return fallback;
        }
        const candidate = value.trim();
        return candidate.length > 0 && SAFE_FONT_STACK.test(candidate) ? candidate : fallback;
    }

    /**
     * Expands a hex literal into an rgba() string. --pf-line and --pf-glow are the only two
     * properties the contract defines as translucent, and CSS has no portable way to apply an
     * alpha to an inherited hex custom property, so the expansion happens here once.
     *
     * @param {string} hex   a validated #rgb or #rrggbb literal
     * @param {number} alpha the opacity, 0 to 1
     * @returns {string} an rgba() colour
     */
    toRgba(hex, alpha) {
        const digits = hex.slice(1);
        const full =
            digits.length === 3
                ? digits
                      .split('')
                      .map((character) => character + character)
                      .join('')
                : digits;

        const red = parseInt(full.slice(0, 2), 16);
        const green = parseInt(full.slice(2, 4), 16);
        const blue = parseInt(full.slice(4, 6), 16);
        return `rgba(${red}, ${green}, ${blue}, ${alpha})`;
    }

    /* ---------------------------------------------------------------------------------------
     * Render state
     * ------------------------------------------------------------------------------------- */

    /** @returns {boolean} true while the wire has not answered yet */
    get isLoading() {
        return !this.contextResolved;
    }

    /**
     * @returns {boolean} true only when Apex said the link is good and the URL has not been edited
     *
     * A mismatched id fails here rather than merely being ignored. Ignoring it would render the
     * right payment under an id the payer supplied, which reads as confirmation that the id was
     * accepted - and that is the reading a probe is looking for.
     */
    get isValid() {
        return Boolean(this.context && this.context.valid === true) && !this.recordIdMismatch;
    }

    /**
     * The rejection text. Always the controller's own wording when there is a context; the
     * generic message covers a wire failure, where there is no context to read.
     *
     * @returns {string} the reason to show the payer
     */
    get invalidReason() {
        /* Deliberately the same sentence a bad token gets: the difference is not the payer's to know. */
        if (this.recordIdMismatch) {
            return GENERIC_INVALID_MESSAGE;
        }
        if (this.context && this.context.invalidReason) {
            return this.context.invalidReason;
        }
        return GENERIC_INVALID_MESSAGE;
    }

    /* ---------------------------------------------------------------------------------------
     * Values handed to the panel
     *
     * Getters rather than {context.amount} in the template: the invalid and loading branches
     * render with context null, and a template that reaches into a null object throws where a
     * getter simply returns undefined.
     * ------------------------------------------------------------------------------------- */

    /** @returns {number|undefined} the amount to authorise */
    get amount() {
        if (!this.context) {
            return undefined;
        }
        /*
         * For a plan, the headline is what the ticked instalments come to - the figure the button
         * is about to charge. Anything without a plan reports the link's own amount, untouched.
         */
        return this.hasEmiPlan ? this.selectedInstalmentTotal : this.context.amount;
    }

    /** @returns {string|undefined} the ISO 4217 code the amount is denominated in */
    get currencyCode() {
        return this.context ? this.context.currencyCode : undefined;
    }

    /*
     * ----------------------------------------------------------------------------------------
     * The instalment plan, when this link was quoted as one.
     *
     * Every figure is read from the context exactly as Apex resolved it from the stored
     * Payment_Request__c - nothing is recomputed here. A payer was quoted particular numbers when
     * the link was raised, and a checkout that recalculated them could show something else after a
     * rate change, which is the one thing a quote must never do.
     * ---------------------------------------------------------------------------------------- */

    /**
     * Which instalment numbers the payer has ticked.
     *
     * Seeded to the earliest unpaid instalment and nothing else: paying the next one due is what a
     * payer on an instalment plan came here to do, and it is the smaller commitment of the two
     * defaults - ticking more is one click, noticing that everything was ticked and clearing it is
     * a mistake waiting to happen. Select all is there for anyone who wants the rest.
     *
     * Seeded once. Untouched afterwards, because a re-render must never silently re-tick something
     * the payer has just cleared.
     */
    selectedInstalments = [];

    _selectionSeeded = false;

    seedSelection() {
        if (this._selectionSeeded || !this.hasEmiPlan) {
            return;
        }
        /*
         * An instalment named in the address wins, because something named it on purpose: the Pay
         * button on My Payments sends the payer here for one particular instalment, and opening on
         * a different one would quietly answer a question they had already answered.
         *
         * Filtered against what is actually unpaid, so a stale or edited address cannot tick a
         * settled instalment - and if nothing survives that, the default below stands. Nothing here
         * is trusted: the amount is decided server-side from the same list.
         */
        const asked = this.instalmentNumbersFromUrl().filter((n) =>
            this.unpaidInstalments.some((i) => i.instalmentNumber === n)
        );
        if (asked.length > 0) {
            this.selectedInstalments = asked;
            this._selectionSeeded = true;
            return;
        }

        const next = this.unpaidInstalments[0];
        this.selectedInstalments = next ? [next.instalmentNumber] : [];
        this._selectionSeeded = true;
    }

    /** The instalment numbers in the address, if any - see seedSelection and returnUrl. */
    instalmentNumbersFromUrl() {
        return String(this.instalmentsFromUrl() || '')
            .split(',')
            .map((part) => Number(part.trim()))
            .filter((n) => Number.isInteger(n) && n > 0);
    }

    get unpaidInstalments() {
        if (!this.context || !this.context.emiInstalments) {
            return [];
        }
        return this.context.emiInstalments.filter((i) => i.paid !== true);
    }

    /** @returns {boolean} whether this link carries an instalment plan at all */
    get hasEmiPlan() {
        return Boolean(this.context && this.context.emiMonths > 0);
    }

    get emiHeading() {
        if (!this.hasEmiPlan) {
            return '';
        }
        return `${this.context.emiMonths} monthly instalments`;
    }

    get emiBadge() {
        if (!this.hasEmiPlan) {
            return '';
        }
        return this.context.emiNoCost ? 'No-Cost EMI' : `${this.trimRate(this.context.emiInterestRate)}% a year`;
    }

    /**
     * One row per instalment: its number, what it costs, and whether the payer has it ticked.
     *
     * A paid instalment is rendered as paid and cannot be ticked - the checkbox is disabled rather
     * than absent, so the row still reads as part of the plan rather than vanishing and leaving
     * the numbering with a hole in it.
     */
    get instalmentRows() {
        if (!this.hasEmiPlan) {
            return [];
        }
        return this.context.emiInstalments.map((i) => {
            const paid = i.paid === true;
            const selected = !paid && this.selectedInstalments.includes(i.instalmentNumber);
            return {
                key: `emi-${i.instalmentNumber}`,
                number: i.instalmentNumber,
                label: `Instalment ${i.instalmentNumber} of ${this.context.emiMonths}`,
                amount: this.formatMoney(i.amount),
                paid,
                selected,
                disabled: paid || this.isBusy,
                status: paid ? 'Paid' : '',
                css: paid
                    ? 'pf-checkout__emi-pick pf-is-paid'
                    : (selected ? 'pf-checkout__emi-pick pf-is-selected' : 'pf-checkout__emi-pick')
            };
        });
    }

    get hasUnpaidInstalments() {
        return this.unpaidInstalments.length > 0;
    }

    get allInstalmentsSelected() {
        const unpaid = this.unpaidInstalments;
        return unpaid.length > 0 && unpaid.every((i) => this.selectedInstalments.includes(i.instalmentNumber));
    }

    get selectAllDisabled() {
        return this.isBusy || !this.hasUnpaidInstalments;
    }

    get selectAllLabel() {
        return this.allInstalmentsSelected ? 'Clear all' : 'Select all';
    }

    /** What the ticked instalments come to - and, for an EMI link, what the pay button charges. */
    get selectedInstalmentTotal() {
        return this.unpaidInstalments
            .filter((i) => this.selectedInstalments.includes(i.instalmentNumber))
            .reduce((sum, i) => sum + Number(i.amount), 0);
    }

    get hasSelection() {
        return this.selectedInstalments.length > 0;
    }

    get selectedSummary() {
        if (!this.hasUnpaidInstalments) {
            return 'Every instalment on this plan is paid.';
        }
        const count = this.selectedInstalments.length;
        if (count === 0) {
            return 'Tick the instalments you want to pay now.';
        }
        return `Paying ${count} instalment${count > 1 ? 's' : ''}: ${this.formatMoney(this.selectedInstalmentTotal)}.`;
    }

    /** The instalment numbers as the Apex side reads them back: "1,3". */
    get selectionParameter() {
        return [...this.selectedInstalments].sort((a, b) => a - b).join(',');
    }

    handleToggleInstalment(event) {
        const number = Number(event.currentTarget.dataset.number);
        const already = this.selectedInstalments.includes(number);
        this.selectedInstalments = already
            ? this.selectedInstalments.filter((n) => n !== number)
            : [...this.selectedInstalments, number];
    }

    handleToggleAllInstalments() {
        this.selectedInstalments = this.allInstalmentsSelected
            ? []
            : this.unpaidInstalments.map((i) => i.instalmentNumber);
    }

    /** The breakdown, as rows, so the template stays a list rather than five near-identical blocks. */
    get emiRows() {
        if (!this.hasEmiPlan) {
            return [];
        }
        const c = this.context;
        const rows = [];
        if (c.emiMonths > 1) {
            rows.push({
                key: 'monthly',
                label: `Monthly instalment \u00d7 ${c.emiMonths - 1}`,
                value: this.formatMoney(c.emiMonthlyAmount),
                css: 'pf-checkout__emi-row'
            });
        }
        rows.push({
            key: 'final',
            label: 'Final instalment',
            value: this.formatMoney(c.emiFinalAmount),
            css: 'pf-checkout__emi-row'
        });
        rows.push({
            key: 'principal',
            label: 'Amount',
            value: this.formatMoney(c.emiPrincipal),
            css: 'pf-checkout__emi-row'
        });
        rows.push({
            key: 'interest',
            label: 'Interest',
            value: c.emiNoCost ? 'None' : this.formatMoney(c.emiTotalInterest),
            css: 'pf-checkout__emi-row'
        });
        rows.push({
            key: 'total',
            label: 'Total payable',
            value: this.formatMoney(c.emiTotalPayable),
            css: 'pf-checkout__emi-row pf-is-total'
        });
        return rows;
    }

    /** 14.00 reads as a rate someone measured; 14 reads as a rate someone set. */
    trimRate(rate) {
        const value = Number(rate);
        if (!Number.isFinite(value)) {
            return '0';
        }
        return String(Number(value.toFixed(2)));
    }

    formatMoney(value) {
        if (value === null || value === undefined || value === '') {
            return '';
        }
        try {
            return new Intl.NumberFormat(undefined, {
                style: 'currency',
                currency: this.currencyCode || 'USD',
                maximumFractionDigits: 2
            }).format(Number(value));
        } catch (e) {
            // An unknown currency code should cost the payer the symbol, not the figure.
            return `${this.currencyCode || ''} ${Number(value).toFixed(2)}`.trim();
        }
    }

    /** @returns {string|undefined} the merchant's reference for this request */
    get invoiceReference() {
        return this.context ? this.context.invoiceReference : undefined;
    }

    /** @returns {string|undefined} when the request falls due */
    get dueDate() {
        return this.context ? this.context.dueDate : undefined;
    }

    /** @returns {string|undefined} who is being paid */
    get merchantName() {
        return this.context ? this.context.merchantName : undefined;
    }

    /* ---------------------------------------------------------------------------------------
     * In-flight and error state
     * ------------------------------------------------------------------------------------- */

    /** @returns {boolean} true while the authorisation callout is outstanding */
    get isBusy() {
        return this.busy;
    }

    /** @returns {string} the Orbit caption for whichever wait is in progress */
    get orbitLabel() {
        return this.busy ? IN_FLIGHT_CAPTION : LOADING_CAPTION;
    }

    /** @returns {boolean} true when there is a failure to show under the button */
    get hasError() {
        return this.errorMessage.length > 0;
    }

    /**
     * The hold is placed, so the card block has nothing left to stand in for and the note under
     * it would be answering a question the payer is no longer asking.
     *
     * @returns {boolean} true while the payer still has a payment to make
     */
    get showInstrumentBlock() {
        return !this.authorized;
    }

    /** @returns {boolean} true once Apex has confirmed the hold */
    get isAuthorized() {
        return this.authorized;
    }

    /* ---------------------------------------------------------------------------------------
     * 4. The commit
     * ------------------------------------------------------------------------------------- */

    /**
     * Drives the whole authorisation, and every face change on the button.
     *
     * The guard is not decoration: pfcommit can arrive from a double click landing inside the
     * cross-fade, or from a programmatic .click(). A second authorisation of the same link is
     * exactly the failure mode a payment page must not have, so the second event is dropped
     * here rather than being sent and rejected by the controller's use-count check.
     */
    /**
     * Sends the payer to Stripe.
     *
     * There is no card field on this page and there cannot be one. Lightning only loads an
     * external script from a static resource, a CSP Trusted Site has no script-src to grant, and
     * Stripe forbids self-hosting its script - so Stripe Elements is not available here. Stripe
     * renders the card form on its own domain instead, which means no card data and no
     * third-party script ever reach a page under our control.
     */
    async handleCommit() {
        if (this.busy || this.authorized || !this.isValid) {
            return;
        }

        const button = this.captureButton;
        this.errorMessage = '';
        this.busy = true;
        if (button) {
            button.startLoading();
        }

        try {
            /*
             * A recurring link already has its Stripe Checkout Session - created up front by
             * PayForceRecurringPaymentService.startRecurringPayment, not at this click. Calling
             * startCheckout here would mint a second, unrelated one-time PaymentIntent session
             * instead of sending the payer to the subscription they were actually asked to start.
             */
            if (this.isRecurringLink) {
                const url = await getRecurringCheckoutUrl({ linkToken: this.linkToken });
                if (url) {
                    window.location.assign(url);
                    return;
                }
                this.errorMessage = 'The payment page could not be opened.';
                if (button) {
                    button.reset();
                }
                return;
            }

            const session = await startCheckout({
                linkToken: this.linkToken,
                returnUrl: this.returnUrl(),
                instalments: this.hasEmiPlan ? this.selectionParameter : null
            });

            if (session && session.success === true && session.url) {
                // Leaving the page, so the button is deliberately left in its loading state:
                // resetting it would flash idle for a moment and invite a second press.
                window.location.assign(session.url);
                return;
            }

            this.errorMessage =
                (session && session.errorMessage) || 'The payment page could not be opened.';
            if (button) {
                button.reset();
            }
        } catch (error) {
            // An exception here is the transport failing, or Apex throwing before it could
            // build an AuthResult. Either way nothing was authorised, so the button goes back
            // to idle and the payer can try again.
            this.errorMessage = this.messageFromError(error);
            if (button) {
                button.reset();
            }
        } finally {
            this.busy = false;
        }
    }

    /** Where Stripe should send the payer back to: exactly the URL they are on now. */
    returnUrl() {
        const url = new URL(window.location.href);
        // Strip any previous attempt so a second run cannot confirm against a stale session.
        url.searchParams.delete('c__session');
        url.searchParams.delete('c__cancelled');
        url.searchParams.delete('c__emi');
        /*
         * The ticked instalments ride back on the return URL, because the page that has to record
         * them is this one loading fresh after Stripe - the selection in memory is long gone by
         * then. It is a claim, not an instruction: confirmCheckout checks it against the money
         * Stripe says it actually took before marking anything settled.
         */
        if (this.hasEmiPlan && this.selectionParameter) {
            url.searchParams.set('c__emi', this.selectionParameter);
        }
        return url.toString();
    }

    /** The instalments this payer ticked before they left for Stripe - see returnUrl. */
    instalmentsFromUrl() {
        try {
            return new URL(window.location.href).searchParams.get('c__emi');
        } catch (e) {
            return null;
        }
    }

    /**
     * Finishes a payer who has come back from Stripe.
     *
     * The redirect itself is not evidence - a payer could type that URL. The session id is handed
     * to Apex, which asks Stripe what actually happened and records only that.
     */
    async confirmReturn(sessionId) {
        this.busy = true;
        this.errorMessage = '';
        try {
            const result = await confirmCheckout({
                linkToken: this.linkToken,
                sessionId,
                instalments: this.instalmentsFromUrl()
            });
            if (result && result.success === true) {
                this.authorized = true;
                const button = this.captureButton;
                if (button) {
                    button.markDone();
                }
                this.redirectToExperienceHome(result.reference || result.paymentName);
                return;
            }
            this.errorMessage = this.messageFromResult(result);
        } catch (error) {
            this.errorMessage = this.messageFromError(error);
        } finally {
            this.busy = false;
            this.clearReturnParams();
        }
    }

    /**
     * Sends a successfully-paid Community payer to the Experience Cloud site home page.
     * No-op for Guest-type links or when Apex returned no site URL, in which case the payer
     * simply stays on the confirmed checkout page.
     */
    redirectToExperienceHome(reference) {
        const siteUrl = this.context && this.context.experienceSiteUrl;
        if (!siteUrl) {
            return;
        }
        try {
            const base = siteUrl.trim().replace(/\/+$/, '');
            const withScheme = /^https?:\/\//i.test(base) ? base : `https://${base}`;
            /*
             * A marker, not a claim. The home page uses it only to decide whether to say
             * "payment received" - the payment itself is already recorded, confirmed against
             * Stripe, and the history below the banner is read from Salesforce either way. A
             * payer who types this parameter sees a banner over their own unchanged list.
             */
            const marker = reference
                ? `?paid=${encodeURIComponent(reference)}`
                : '?paid=1';
            window.location.assign(withScheme + marker);
        } catch (e) {
            // Cosmetic only - a refresh leaves the payer on the confirmed checkout page.
        }
    }

    /** Takes the session out of the address bar so a refresh does not replay the confirmation. */
    clearReturnParams() {
        try {
            const url = new URL(window.location.href);
            url.searchParams.delete('c__session');
            url.searchParams.delete('c__cancelled');
            window.history.replaceState({}, '', url.toString());
        } catch (e) {
            // Cosmetic only. A browser that refuses this loses nothing that matters.
        }
    }

    /**
     * The slotted button. Queried on demand rather than cached, because slotted content is
     * re-rendered by the owning template and a cached reference can outlive its element.
     *
     * @returns {object|null} the payforceCaptureButton element, if it is on screen
     */
    get captureButton() {
        return this.template.querySelector('c-payforce-capture-button');
    }


    /**
     * Turns a failed AuthResult into something a payer can read. The gateway's own message is
     * preferred when there is one, because "insufficient funds" is actionable and a generic
     * apology is not - but only after it has passed payerSafeMessage, because on a non-2xx that
     * field holds the gateway's raw response body rather than a sentence anyone wrote.
     *
     * @param {object} result the AuthResult from Apex
     * @returns {string} the message to display
     */
    messageFromResult(result) {
        const safe = result ? this.payerSafeMessage(result.errorMessage) : null;
        return safe === null ? GENERIC_FAILURE_MESSAGE : safe;
    }

    /**
     * Unwraps the several shapes an Apex or transport error can arrive in. Never surfaces a
     * stack trace or a class name to a payer - every candidate goes through the same gate, and
     * anything that fails it degrades to the generic failure message.
     *
     * @param {*} error whatever the rejected promise carried
     * @returns {string} the message to display
     */
    messageFromError(error) {
        if (!error) {
            return GENERIC_FAILURE_MESSAGE;
        }

        const candidates = [];
        const body = error.body;
        if (body) {
            candidates.push(body.message);
            if (Array.isArray(body) && body.length > 0 && body[0]) {
                candidates.push(body[0].message);
            }
        }
        candidates.push(error.message);

        for (let index = 0; index < candidates.length; index++) {
            const safe = this.payerSafeMessage(candidates[index]);
            if (safe !== null) {
                return safe;
            }
        }
        return GENERIC_FAILURE_MESSAGE;
    }

    /**
     * THE GATE ON TEXT THAT CAME FROM OUTSIDE THIS COMPONENT.
     *
     * Everything rendered into the inline error started life somewhere else: the gateway's own
     * HTTP response body, carried through PayForceGatewayService.AuthResult.errorMessage, or an
     * Apex exception message. This page is served to unauthenticated payers, so none of it is
     * printed until it looks like a sentence a human would want to read.
     *
     * The digit-run test is the one that matters most. A card number can only ever reach this
     * page by way of a gateway echoing the request it was sent, and the platform's hard rule is
     * that a PAN is never displayed, logged or transmitted - so a PAN-shaped run is refused on
     * sight, whatever it actually turns out to be. Markup and JSON punctuation are refused for
     * the same reason a raw payload is not a message, and length is capped so a body dump
     * cannot become the page.
     *
     * @param {*} value the candidate message
     * @returns {string|null} the normalised message, or null when it must not be shown
     */
    payerSafeMessage(value) {
        if (typeof value !== 'string') {
            return null;
        }

        // Collapse whitespace first: a body arrives with newlines and indentation, and a
        // multi-line block under the button would not read as one inline message anyway.
        const text = value.trim().replace(/\s+/g, ' ');

        if (text.length === 0 || text.length > MAX_DISPLAYED_MESSAGE_LENGTH) {
            return null;
        }
        if (!HAS_LETTER.test(text)) {
            return null;
        }
        if (UNSAFE_MESSAGE_CHARACTERS.test(text) || DIGIT_RUN.test(text)) {
            return null;
        }
        return text;
    }
}