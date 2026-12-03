/**
 * payforceGatewayLoader
 * =====================
 * Loads each gateway's own on-page script, once per page, and hands back its entry point - the
 * Stripe constructor, or the `paypal` global once its JS SDK has loaded. A service module, not a
 * component: it has no template and renders nothing.
 *
 * WAS payforceStripeLoader. Renamed when PayPal Card Fields needed the identical "inject one
 * script tag, cache the in-flight load, hand back the global" logic Stripe already had here -
 * duplicating it into a second file would have meant two copies of the same caching bug surface
 * to keep in sync. Everything below the PayPal section is unchanged from that file. Also holds
 * createBodyPortal, the workaround PayPal's own mounting needs and Stripe's never did - see that
 * function's own header.
 *
 * WHY THIS EXISTS, AND WHY IT IS NOT platformResourceLoader
 *   lightning/platformResourceLoader only loads from a static resource, and both Stripe's and
 *   PayPal's terms forbid self-hosting their JS - the script must come from js.stripe.com /
 *   paypal.com so their own fraud tooling and security patches actually reach the payer. So the
 *   tag is injected directly, for both gateways.
 *
 *   That is allowed here because https://js.stripe.com and https://www.paypal.com are CSP Trusted
 *   Sites in this org (see cspTrustedSites/Stripe_JS and cspTrustedSites/PayPal_JS). Without the
 *   entry the browser refuses the script and nothing on this page works; with it the load was
 *   verified against the running Experience site rather than assumed. api.stripe.com is trusted
 *   alongside Stripe.js, because Stripe.js talks to it from the payer's browser when it tokenises
 *   a card - PayPal's Card Fields do the equivalent talking from inside their own hosted iframes,
 *   already on the paypal.com origin the script itself loaded from.
 *
 * ONE LOAD PER PAGE, PER GATEWAY
 *   Neither script is safe to load twice - a second copy re-registers its global and can detach
 *   the iframes/fields the first one mounted. Each gateway's in-flight promise is cached at module
 *   scope under its own key, so every caller in the page shares one load whether they ask before,
 *   during or after it, and Stripe's cache can never collide with PayPal's.
 *
 * WHAT THIS DOES NOT DO
 *   It never sees a card number. The scripts it loads mount each gateway's own iframes; the PAN is
 *   typed into that gateway's origin, not ours, and what comes back to us is an opaque id or order
 *   reference. That is the whole reason the checkout can look like our page and still stay out of
 *   PCI scope.
 */

const STRIPE_JS_URL = 'https://js.stripe.com/v3/';

/** How long to wait before calling it a failure. A blocked script never fires onerror in some browsers. */
const LOAD_TIMEOUT_MS = 15000;

/** Stripe's own single in-flight or settled load for this page. See ONE LOAD PER PAGE above. */
let loadPromise = null;

/**
 * @returns {Promise<Function>} resolves with window.Stripe, rejects when the script cannot load
 */
export function loadStripeJs() {
    if (window.Stripe) {
        return Promise.resolve(window.Stripe);
    }
    if (loadPromise) {
        return loadPromise;
    }

    loadPromise = new Promise((resolve, reject) => {
        let settled = false;
        const finish = (fn, value) => {
            if (!settled) {
                settled = true;
                fn(value);
            }
        };

        /*
         * An existing tag is reused rather than a second one added. Another component on the page
         * may have started the same load, and two tags is exactly the double-load this module
         * exists to prevent.
         */
        let script = document.querySelector(`script[src="${STRIPE_JS_URL}"]`);
        if (!script) {
            script = document.createElement('script');
            script.src = STRIPE_JS_URL;
            script.async = true;
            document.head.appendChild(script);
        }

        script.addEventListener('load', () => {
            if (window.Stripe) {
                finish(resolve, window.Stripe);
            } else {
                finish(reject, new Error('Stripe.js loaded but defined no Stripe global.'));
            }
        });
        script.addEventListener('error', () => {
            // Almost always CSP: js.stripe.com missing from Trusted Sites, or the site's script
            // security level refusing it. Nothing the payer can act on, so the caller degrades.
            finish(reject, new Error('Stripe.js was blocked by the page.'));
        });

        window.setTimeout(() => {
            if (window.Stripe) {
                finish(resolve, window.Stripe);
            } else {
                finish(reject, new Error('Stripe.js did not load in time.'));
            }
        }, LOAD_TIMEOUT_MS);
    });

    /*
     * A failed load is not cached. The next caller gets a fresh attempt, because the usual cause is
     * a transient network failure and a permanently poisoned promise would make a reload the only
     * way to recover on a page the payer is trying to pay from.
     */
    loadPromise = loadPromise.catch((error) => {
        loadPromise = null;
        throw error;
    });

    return loadPromise;
}

/* ---------------------------------------------------------------------------------------------
 * Razorpay
 *
 * One script, checkout.js, which defines the `Razorpay` constructor. Loaded from checkout.razorpay.com
 * for the same reason Stripe.js is - Razorpay's terms do not allow self-hosting it - and allowed by the
 * Razorpay_* CSP Trusted Sites. Unlike Stripe's, it mounts nothing in our page: `new Razorpay(options).open()`
 * raises Razorpay's own payment window over it, so what the payer types never enters this document.
 * ------------------------------------------------------------------------------------------ */

const RAZORPAY_JS_URL = 'https://checkout.razorpay.com/v1/checkout.js';

let razorpayPromise = null;

/**
 * @returns {Promise<Function>} resolves with window.Razorpay, rejects when the script cannot load
 */
export function loadRazorpayJs() {
    if (window.Razorpay) {
        return Promise.resolve(window.Razorpay);
    }
    if (razorpayPromise) {
        return razorpayPromise;
    }

    razorpayPromise = new Promise((resolve, reject) => {
        let settled = false;
        const finish = (fn, value) => {
            if (!settled) {
                settled = true;
                fn(value);
            }
        };

        // An existing tag is reused rather than a second one added - two tags is the double-load this
        // module exists to prevent.
        let script = document.querySelector(`script[src="${RAZORPAY_JS_URL}"]`);
        if (!script) {
            script = document.createElement('script');
            script.src = RAZORPAY_JS_URL;
            script.async = true;
            document.head.appendChild(script);
        }

        script.addEventListener('load', () => {
            if (window.Razorpay) {
                finish(resolve, window.Razorpay);
            } else {
                finish(reject, new Error('Razorpay Checkout loaded but defined no Razorpay global.'));
            }
        });
        script.addEventListener('error', () => {
            // Almost always CSP: checkout.razorpay.com missing from Trusted Sites.
            finish(reject, new Error('Razorpay Checkout was blocked by the page.'));
        });

        window.setTimeout(() => {
            if (window.Razorpay) {
                finish(resolve, window.Razorpay);
            } else {
                finish(reject, new Error('Razorpay Checkout did not load in time.'));
            }
        }, LOAD_TIMEOUT_MS);
    });

    // A failed load is not cached: the next payer action gets a fresh attempt.
    razorpayPromise = razorpayPromise.catch((error) => {
        razorpayPromise = null;
        throw error;
    });
    return razorpayPromise;
}

/* ---------------------------------------------------------------------------------------------
 * Braintree
 *
 * Braintree's browser SDK is three small scripts that all hang off one `braintree` global: the client
 * (needed by everything), Hosted Fields (cards) and us-bank-account (ACH). Loaded from
 * js.braintreegateway.com for the same reason Stripe.js is - Braintree's terms forbid self-hosting -
 * and allowed by the Braintree_* CSP Trusted Sites. Like Stripe's, the in-flight load is cached so
 * every caller on the page shares one, and a failed load is not cached.
 * ------------------------------------------------------------------------------------------ */

const BRAINTREE_SDK_VERSION = '3.146.0';
const BRAINTREE_SCRIPT_URLS = ['client', 'hosted-fields', 'us-bank-account'].map(
    (name) => `https://js.braintreegateway.com/web/${BRAINTREE_SDK_VERSION}/js/${name}.min.js`
);

let braintreePromise = null;

/*
 * Braintree's bundled messaging library (framebus) checks where a message came from with a BARE
 * `location.href`. Inside Lightning Web Security's sandbox the bare `location` is undefined, so that
 * check throws on every message the three Hosted Fields iframes send - they never report ready, and the
 * card boxes sit on "Loading secure payment field" forever with nothing on screen to say why.
 * `window.location.href` is the same value and does exist in the sandbox, so the script is fetched,
 * that one expression is rewritten, and it is run in the page. Only done when the pattern is actually
 * there; any file without it, or any failure along the way, falls back to the plain script tag.
 */
const BARE_LOCATION_HREF = /(\.href\s*=\s*)location\.href/g;

async function runPatchedScript(src) {
    const response = await fetch(src);
    if (!response.ok) {
        throw new Error('The Braintree SDK could not be fetched.');
    }
    const source = await response.text();
    if (!BARE_LOCATION_HREF.test(source)) {
        return false;
    }
    BARE_LOCATION_HREF.lastIndex = 0;
    // eslint-disable-next-line no-new-func
    new Function(source.replace(BARE_LOCATION_HREF, '$1window.location.href')).call(window);
    return true;
}

function loadScriptTag(src) {
    return runPatchedScript(src)
        .then((ran) => (ran ? undefined : loadScriptElement(src)))
        .catch(() => loadScriptElement(src));
}

function loadScriptElement(src) {
    return new Promise((resolve, reject) => {
        let script = document.querySelector(`script[src="${src}"]`);
        if (script && script.dataset.pfLoaded === 'true') {
            resolve();
            return;
        }
        if (!script) {
            script = document.createElement('script');
            script.src = src;
            script.async = true;
            document.head.appendChild(script);
        }
        script.addEventListener('load', () => {
            script.dataset.pfLoaded = 'true';
            resolve();
        });
        script.addEventListener('error', () => reject(new Error('The Braintree SDK was blocked by the page.')));
        window.setTimeout(() => reject(new Error('The Braintree SDK did not load in time.')), LOAD_TIMEOUT_MS);
    });
}

/**
 * @returns {Promise<object>} resolves with the `braintree` global once client, hosted-fields and
 *          us-bank-account have all loaded; rejects when any of them cannot
 */
export function loadBraintreeJs() {
    if (braintreePromise) {
        return braintreePromise;
    }
    braintreePromise = Promise.all(BRAINTREE_SCRIPT_URLS.map(loadScriptTag))
        .then(() => {
            if (!window.braintree || !window.braintree.client) {
                throw new Error('The Braintree SDK loaded but defined no braintree global.');
            }
            return window.braintree;
        })
        .catch((error) => {
            braintreePromise = null;
            throw error;
        });
    return braintreePromise;
}

/**
 * The Hosted Fields `styles` object from the --pf-* properties on the host - the Braintree counterpart
 * of appearanceFromTheme, so the three card fields read as part of this page. Only properties Hosted
 * Fields documents as styleable are used; the box around each field is drawn by our own CSS.
 */
export function braintreeStyleFromTheme(host) {
    const read = (name, fallback) => {
        try {
            const value = getComputedStyle(host).getPropertyValue(name).trim();
            return value.length > 0 ? value : fallback;
        } catch (e) {
            return fallback;
        }
    };
    const ink = read('--pf-ink', '#16171A');
    const font = read('--pf-font', 'system-ui, sans-serif');
    return {
        input: {
            color: ink,
            'font-family': font,
            'font-size': '15px'
        },
        '.invalid': { color: '#BA0517' }
    };
}

/**
 * Builds the Elements appearance object from the --pf-* custom properties already on the host.
 *
 * This is what makes Stripe's fields look like the rest of the checkout rather than like Stripe.
 * The same tokens the panel, the button and the Orbit read are handed to Elements, so a merchant
 * who changes their accent colour in the Config Hub changes the card fields with it - which is
 * exactly what the Live Portal preview promises.
 *
 * @param {Element} host the element the --pf-* properties were written onto
 * @returns {object} an Elements `appearance` object
 */
export function appearanceFromTheme(host) {
    const read = (name, fallback) => {
        try {
            const value = getComputedStyle(host).getPropertyValue(name).trim();
            return value.length > 0 ? value : fallback;
        } catch (e) {
            return fallback;
        }
    };

    const card = read('--pf-card', '#FFFFFF');
    const ink = read('--pf-ink', '#16171A');
    const accent = read('--pf-accent', '#0176D3');
    const muted = read('--pf-muted', '#7AAACE');
    const font = read('--pf-font', 'system-ui, sans-serif');

    return {
        /*
         * 'night' would invert Stripe's own defaults underneath our overrides and fight them. The
         * flat base is neutral, so every colour below is the one that actually lands.
         */
        theme: 'flat',
        variables: {
            colorPrimary: accent,
            colorBackground: card,
            colorText: ink,
            colorTextSecondary: muted,
            colorTextPlaceholder: muted,
            colorDanger: '#BA0517',
            fontFamily: font,
            borderRadius: '10px',
            spacingUnit: '4px'
        },
        rules: {
            '.Input': {
                border: `1px solid ${hexToRgba(accent, 0.28)}`,
                boxShadow: 'none',
                color: ink
            },
            '.Input:focus': {
                border: `1px solid ${accent}`,
                boxShadow: `0 0 0 2px ${hexToRgba(accent, 0.28)}`
            },
            '.Label': {
                color: muted,
                fontWeight: '600'
            },
            '.Tab': {
                border: `1px solid ${hexToRgba(accent, 0.28)}`,
                boxShadow: 'none'
            },
            '.Tab--selected': {
                border: `1px solid ${accent}`,
                color: ink
            }
        }
    };
}

/**
 * Expands a hex literal into rgba(). Elements takes CSS colour strings, and the translucent values
 * the checkout uses for hairlines have no portable hex form.
 *
 * Anything that is not a #rgb or #rrggbb literal is returned untouched: the value may already be an
 * rgb() string read off a computed style, and mangling it would be worse than passing it through.
 */
function hexToRgba(colour, alpha) {
    if (typeof colour !== 'string' || !/^#(?:[0-9a-f]{3}|[0-9a-f]{6})$/i.test(colour.trim())) {
        return colour;
    }
    const digits = colour.trim().slice(1);
    const full =
        digits.length === 3
            ? digits
                  .split('')
                  .map((c) => c + c)
                  .join('')
            : digits;
    const red = parseInt(full.slice(0, 2), 16);
    const green = parseInt(full.slice(2, 4), 16);
    const blue = parseInt(full.slice(4, 6), 16);
    return `rgba(${red}, ${green}, ${blue}, ${alpha})`;
}

/* ---------------------------------------------------------------------------------------
 * PayPal
 *
 * The JS SDK URL itself carries the Client ID and currency as query params - unlike Stripe,
 * where the key is handed to the constructor after a single fixed script loads. That means two
 * merchants (or the same merchant's sandbox vs live connection) can legitimately need two
 * different script tags in the same browser session, so the cache below is keyed on the exact
 * src rather than being one module-level promise the way Stripe's is.
 * ------------------------------------------------------------------------------------- */

const PAYPAL_SDK_BASE_URL = 'https://www.paypal.com/sdk/js';

/** Every in-flight or settled PayPal SDK load this page has asked for, keyed on its exact src. */
const payPalLoadPromises = new Map();

/**
 * Loads the PayPal JS SDK with the Card Fields component enabled and hands back window.paypal.
 *
 * @param {string} clientId the connection's PayPal Client ID - public by design, the same way a
 *   Stripe publishable key is; the Secret never reaches this module or the browser at all.
 * @param {string} currencyCode ISO currency for this checkout, e.g. 'USD'. Falls back to USD,
 *   the SDK's own default, if the context has not resolved one yet.
 * @returns {Promise<object>} resolves with window.paypal, rejects when the script cannot load
 */
export function loadPayPalJs(clientId, currencyCode) {
    if (!clientId) {
        return Promise.reject(new Error('No PayPal Client ID was supplied to load the SDK with.'));
    }
    const params = new URLSearchParams({
        'client-id': clientId,
        currency: currencyCode || 'USD',
        components: 'card-fields',
        intent: 'capture'
    });
    const src = `${PAYPAL_SDK_BASE_URL}?${params.toString()}`;

    if (window.paypal && window.paypal.CardFields) {
        return Promise.resolve(window.paypal);
    }
    if (payPalLoadPromises.has(src)) {
        return payPalLoadPromises.get(src);
    }

    let promise = new Promise((resolve, reject) => {
        let settled = false;
        const finish = (fn, value) => {
            if (!settled) {
                settled = true;
                fn(value);
            }
        };

        // Reused rather than duplicated, same reasoning as Stripe's load above - two tags for the
        // same src is exactly the double-load this cache exists to prevent.
        let script = document.querySelector(`script[src="${src}"]`);
        if (!script) {
            script = document.createElement('script');
            script.src = src;
            script.async = true;
            document.head.appendChild(script);
        }

        script.addEventListener('load', () => {
            if (window.paypal && window.paypal.CardFields) {
                finish(resolve, window.paypal);
            } else {
                finish(reject, new Error('The PayPal SDK loaded but Card Fields is not on it.'));
            }
        });
        script.addEventListener('error', () => {
            // Almost always CSP: www.paypal.com missing from Trusted Sites, or a bad Client ID
            // the SDK's own server-side check rejected before it could return a script body.
            finish(reject, new Error('The PayPal SDK was blocked by the page.'));
        });

        window.setTimeout(() => {
            if (window.paypal && window.paypal.CardFields) {
                finish(resolve, window.paypal);
            } else {
                finish(reject, new Error('The PayPal SDK did not load in time.'));
            }
        }, LOAD_TIMEOUT_MS);
    });

    // A failed load is not cached, same reasoning as Stripe's - the next caller gets a fresh
    // attempt rather than a permanently poisoned promise.
    promise = promise.catch((error) => {
        payPalLoadPromises.delete(src);
        throw error;
    });
    payPalLoadPromises.set(src, promise);
    return promise;
}

/**
 * Builds Card Fields' own `style` object from the same --pf-* custom properties Stripe's
 * appearanceFromTheme reads, so the two gateways' embedded fields look like one design rather
 * than two. Card Fields' styling API is narrower than Stripe Elements' - a flat property map per
 * state rather than a full rules/variables object - so this is the closest achievable match, not
 * a guaranteed pixel match.
 *
 * padding AND line-height, TRIED AS A HEIGHT FIX, KEPT FOR TYPOGRAPHY ONLY
 *   PayPal's own Card Fields guide claims the field "fills the entire space of the parent
 *   container" - tested live, giving it a 2.5rem container plus these two properties still
 *   measured 78px, unchanged. Whatever that claim means for this SDK, it is not "shrinks to the
 *   height given" in practice - see payforceCheckoutSurface.css's own min-height override on
 *   .pf-surface__mount[data-paypal], which is the real accommodation for that 78px, not this.
 *   These two stay because they match the rest of the form's typography inside the field
 *   regardless, not because they control its height.
 *
 * UNVERIFIED: the exact set of style keys Card Fields honours today (input/.invalid/:focus below
 * follow PayPal's published Hosted Fields/Card Fields styling examples) - anything it does not
 * recognise is simply ignored rather than rejected, so a stale key degrades to unstyled rather
 * than breaking the mount; confirmed against the real fields during live verification.
 *
 * @param {Element} host the element the --pf-* properties were written onto
 * @returns {object} a Card Fields `style` object
 */
export function paypalStyleFromTheme(host) {
    const read = (name, fallback) => {
        try {
            const value = getComputedStyle(host).getPropertyValue(name).trim();
            return value.length > 0 ? value : fallback;
        } catch (e) {
            return fallback;
        }
    };

    const ink = read('--pf-ink', '#16171A');
    const muted = read('--pf-muted', '#7AAACE');
    const font = read('--pf-font', 'system-ui, sans-serif');

    return {
        input: {
            color: ink,
            'font-family': font,
            'font-size': '14px',
            // Matches .pf-surface__field-box's own padding: 0.62rem 0.75rem (10px 12px at the
            // default root size) and its line-height of 1.25 - the same box every other field on
            // this form already uses, so PayPal's field computes to the same height as theirs.
            padding: '10px 12px',
            'line-height': '1.25'
        },
        '.invalid': {
            color: '#BA0517'
        },
        ':focus': {
            color: ink
        },
        '::placeholder': {
            color: muted
        }
    };
}

/* ---------------------------------------------------------------------------------------
 * The body portal
 *
 * PayPal's Card Fields SDK (zoid) does not simply append an iframe into the container it is
 * given the way Stripe's Elements.mount does - it does its own internal DOM placement. Tried and
 * ruled out, in order: the container had real dimensions and was genuinely in the live document
 * (confirmed); the component's shadow mode was not the cause (confirmed - switching
 * payforceCheckoutSurface to real native shadow DOM, still fully synthetic-shadow-compatible per
 * LWC's own rules, made no difference at all - the fields landed in the exact same wrong spot,
 * under both shadow modes). The one thing that DID work when checked directly is a container that
 * was never inside any component's DOM subtree in the first place - one appended straight to
 * document.body. This works around zoid's placement rather than explaining it: WHY it picks the
 * ancestor it does remains unverified; what is verified is that giving it a container with no
 * component ancestry at all keeps it exactly where it is put.
 * ------------------------------------------------------------------------------------------- */

/** z-index for a portal container - high enough to sit above the checkout card's own chrome, without reaching for an arbitrary huge number this page has no other stacking context to compete with. */
const PORTAL_Z_INDEX = '10';

/**
 * Creates a plain container appended directly to document.body and keeps it sized and positioned
 * to sit exactly over `placeholder` - the pf-surface__mount box already in the page's own layout.
 * The placeholder is read for its position and size only; nothing is ever mounted into it, and it
 * stays present underneath purely so the card still lays out and looks right if the portal is
 * ever a frame late to catch up (a fresh load, a slow reposition).
 *
 * ABSOLUTE, NOT FIXED: position: absolute against the document's own coordinate space means the
 * portal scrolls with the page the ordinary way - no scroll listener has to fight the payer's own
 * scrolling to keep a fixed-position node lined up. Only a genuine layout change - the box resizing
 * or moving for a reason that has nothing to do with scrolling - needs a reposition, which
 * ResizeObserver and a window resize listener both catch.
 *
 * @param {Element} placeholder the pf-surface__mount box to visually track
 * @returns {{ container: HTMLElement, reposition: Function, destroy: Function }}
 */
export function createBodyPortal(placeholder) {
    const container = document.createElement('div');
    container.style.position = 'absolute';
    container.style.zIndex = PORTAL_Z_INDEX;
    /*
     * No overflow: hidden here, deliberately - it was tried as a defensive clip against the field
     * overflowing its box, and is not needed now that paypalStyleFromTheme gives Card Fields the
     * padding/line-height that made it compute the box's own intended height in the first place
     * (see that function's header). Zoid's field also mounts helper iframes of its own alongside
     * the visible one (a prerender frame, a close-detection frame) that are not necessarily
     * confined to this container's own box - clipping was never confirmed safe against those, and
     * is exactly the kind of change that can silently break focus/click handling while looking
     * fine, which is reason enough to leave it out unless a real overflow shows up again.
     */
    document.body.appendChild(container);

    const reposition = () => {
        if (!placeholder.isConnected) {
            // The card the placeholder belonged to is gone - nothing left to track. destroy()
            // (called from the owning page's disconnectedCallback) is what actually removes this
            // container; this just stops it from being dragged to (0,0) in the meantime.
            return;
        }
        const rect = placeholder.getBoundingClientRect();
        container.style.top = `${rect.top + window.scrollY}px`;
        container.style.left = `${rect.left + window.scrollX}px`;
        container.style.width = `${rect.width}px`;
        container.style.height = `${rect.height}px`;
    };
    reposition();

    // ResizeObserver alone would miss a move that leaves the box's own size unchanged - a row
    // above it appearing or disappearing, for instance - so the window listener stays alongside it
    // rather than replacing it.
    let resizeObserver = null;
    try {
        resizeObserver = new ResizeObserver(reposition);
        resizeObserver.observe(placeholder);
        // A row above the box appearing or vanishing (a "loading" or error line) moves the box without
        // resizing it, but it does change the page's own height - so the page is watched too.
        resizeObserver.observe(document.body);
    } catch (e) {
        // No ResizeObserver in this browser. The window listener below still catches the ordinary
        // case - a viewport resize - just not a same-size layout shift.
    }
    window.addEventListener('resize', reposition);

    let destroyed = false;
    const destroy = () => {
        if (destroyed) {
            return;
        }
        destroyed = true;
        if (resizeObserver) {
            resizeObserver.disconnect();
        }
        window.removeEventListener('resize', reposition);
        container.remove();
    };

    return { container, reposition, destroy };
}
