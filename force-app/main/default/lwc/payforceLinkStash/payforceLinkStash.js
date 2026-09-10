/**
 * payforceLinkStash
 * ------------------
 * A module, not a component - no .html, imported for its exports. Carries a payment link's
 * token/record id/audience across a hop this codebase does not control: Salesforce's own
 * Requires-Login page gate and its native post-login redirect.
 *
 * WHY THIS EXISTS
 *   The Checkout page requires authentication - no Guest sharing, no Guest Apex access, by
 *   deliberate decision. That means the platform redirects an unauthenticated visitor to /login
 *   before the Checkout component (or any of its code) ever loads, and its own startURL-based
 *   return trip does not reliably preserve a query string. There is no point in that round trip
 *   where Checkout's own JavaScript can intervene, because it never runs before the redirect.
 *
 *   payforceLinkLanding is the page that CAN run first: it sits on a page with no login
 *   requirement, does no Apex call and touches no Salesforce data, so it needs no Guest access to
 *   anything. Its only job is to read the token out of the URL, write it here, and send the payer
 *   on to Checkout with no query string left to lose. Checkout reads it back with take().
 *
 * SESSIONSTORAGE FIRST, LOCALSTORAGE SECOND
 *   sessionStorage is scoped to one tab and one sign-in, which is the right default for a bearer
 *   credential. localStorage is the fallback for exactly the case observed in testing: the
 *   platform's own login round trip did not return to a context sessionStorage considers the same
 *   tab. localStorage is timestamped and discarded past MAX_AGE_MS so a token does not outlive a
 *   reasonable login window in the more persistent store.
 *
 * READ ONCE. Both stores are cleared the moment a value is taken, successful or not - this is a
 * relay for one hop, not a place a token is meant to sit.
 */

const KEY_TOKEN = 'gatewayforce.checkout.token';
const KEY_RECORD = 'gatewayforce.checkout.record';
const KEY_AUDIENCE = 'gatewayforce.checkout.audience';
const KEY_KIND = 'gatewayforce.checkout.kind';
const KEY_STAMP = 'gatewayforce.checkout.stamp';
const MAX_AGE_MS = 15 * 60 * 1000;

/**
 * @param {string} token @param {string|null} [recordId] @param {string|null} [audience]
 * @param {string|null} [kind] what the link is for beyond a plain one-time payment - e.g.
 *   'recurring'. Absent for every existing caller, exactly as audience/recordId already are,
 *   so an older call site that only ever passed three arguments is unaffected.
 */
export function stash(token, recordId, audience, kind) {
    const stamp = String(Date.now());
    writeTo(safeStorage('sessionStorage'), token, recordId, audience, kind, null);
    writeTo(safeStorage('localStorage'), token, recordId, audience, kind, stamp);
}

/** @returns {{token: string, recordId: string|null, audience: string|null, kind: string|null}|null} */
export function take() {
    const fromSession = takeFrom(safeStorage('sessionStorage'), false);
    if (fromSession) {
        clear(safeStorage('localStorage'));
        return fromSession;
    }
    return takeFrom(safeStorage('localStorage'), true);
}

function writeTo(store, token, recordId, audience, kind, stamp) {
    if (!store) {
        return;
    }
    try {
        store.setItem(KEY_TOKEN, token);
        setOrRemove(store, KEY_RECORD, recordId);
        setOrRemove(store, KEY_AUDIENCE, audience);
        setOrRemove(store, KEY_KIND, kind);
        setOrRemove(store, KEY_STAMP, stamp);
    } catch (e) {
        /*
         * Private browsing, or storage switched off. Nothing to do but carry on - the redirect
         * still happens, the payer still reaches the site, they simply land without the link.
         * Better than refusing to send them onward at all.
         */
    }
}

function takeFrom(store, checkAge) {
    if (!store) {
        return null;
    }
    try {
        if (checkAge) {
            const stamp = Number(store.getItem(KEY_STAMP));
            if (!stamp || Date.now() - stamp > MAX_AGE_MS) {
                clear(store);
                return null;
            }
        }
        const token = store.getItem(KEY_TOKEN);
        const recordId = store.getItem(KEY_RECORD);
        const audience = store.getItem(KEY_AUDIENCE);
        const kind = store.getItem(KEY_KIND);
        clear(store);
        if (!token || !token.trim().length) {
            return null;
        }
        return { token: token.trim(), recordId: recordId || null, audience: audience || null, kind: kind || null };
    } catch (e) {
        return null;
    }
}

function clear(store) {
    if (!store) {
        return;
    }
    try {
        store.removeItem(KEY_TOKEN);
        store.removeItem(KEY_RECORD);
        store.removeItem(KEY_AUDIENCE);
        store.removeItem(KEY_KIND);
        store.removeItem(KEY_STAMP);
    } catch (e) {
        // Nothing left to do if the store itself is unavailable.
    }
}

function setOrRemove(store, key, value) {
    if (value) {
        store.setItem(key, value);
    } else {
        store.removeItem(key);
    }
}

/** window.sessionStorage/localStorage can throw just by being touched in some contexts. */
function safeStorage(name) {
    try {
        return window[name];
    } catch (e) {
        return null;
    }
}