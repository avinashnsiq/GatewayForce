import { LightningElement, api } from 'lwc';

/**
 * payforceIcon
 * ------------
 * The prototype pulls Font Awesome from a CDN. Lightning and Experience Cloud both block that under
 * their default CSP, and a webfont static resource would ship ~200KB to render two dozen glyphs. So
 * the icons are inline SVG paths on a 24x24 stroke grid, drawn to match the prototype's set.
 *
 * One <svg> with up to three bound <path d> values keeps the template flat — LWC has no innerHTML,
 * and a template with one branch per icon would be forty branches long.
 *
 * Usage:  <c-payforce-icon name="receipt" size="16"></c-payforce-icon>
 * Colour comes from `currentColor`, so the parent sets it with plain CSS.
 */

const ICONS = {
    // navigation
    gauge: ['M12 14a2 2 0 100-4 2 2 0 000 4z', 'M13.4 12.6L17 9', 'M3.5 18a9.5 9.5 0 1117 0'],
    receipt: ['M5 21V4a1 1 0 011-1h12a1 1 0 011 1v17l-3-2-3 2-3-2-3 2z', 'M8.5 8h7M8.5 12h7'],
    rotateLeft: ['M3 6v5h5', 'M3.5 11a8.5 8.5 0 113 8.4'],
    rotateRight: ['M21 6v5h-5', 'M20.5 11a8.5 8.5 0 10-3 8.4'],
    bank: ['M3 10h18', 'M12 3L3 8h18l-9-5z', 'M6 10v7M10 10v7M14 10v7M18 10v7', 'M3 21h18'],
    users: ['M16 20v-1.5a4 4 0 00-4-4H6a4 4 0 00-4 4V20', 'M9 10.5a3.5 3.5 0 100-7 3.5 3.5 0 000 7z', 'M22 20v-1.5a4 4 0 00-3-3.87'],
    sliders: ['M4 6h16M4 12h16M4 18h16', 'M9 4v4M15 10v4M7 16v4'],

    // topbar
    search: ['M11 18a7 7 0 100-14 7 7 0 000 14z', 'M20 20l-4-4'],
    bell: ['M18 8a6 6 0 10-12 0c0 6-2 7-2 7h16s-2-1-2-7z', 'M13.7 20a2 2 0 01-3.4 0'],
    help: ['M12 21a9 9 0 100-18 9 9 0 000 18z', 'M9.6 9.5a2.5 2.5 0 014.7 1.2c0 1.7-2.5 2.5-2.5 2.5', 'M12 17.5h.01'],
    chevronsLeft: ['M11 17l-5-5 5-5', 'M18 17l-5-5 5-5'],
    chevronDown: ['M6 9l6 6 6-6'],
    close: ['M18 6L6 18', 'M6 6l12 12'],
    menu: ['M4 7h16M4 12h16M4 17h16'],

    // dashboard
    wallet: ['M3 8a2 2 0 012-2h13a1 1 0 011 1v2', 'M3 8v9a2 2 0 002 2h14a1 1 0 001-1v-3', 'M21 10v4h-4a2 2 0 010-4h4z'],
    chartLine: ['M4 4v16h16', 'M7.5 14.5l3.5-4 3 3 4.5-6'],
    link: ['M10 13a4 4 0 006 .5l2.5-2.5a4 4 0 00-5.7-5.7L11.5 6.7', 'M14 11a4 4 0 00-6-.5L5.5 13a4 4 0 005.7 5.7l1.3-1.3'],
    download: ['M12 3v11', 'M8 11l4 4 4-4', 'M4 20h16'],
    fileExport: ['M14 3H7a1 1 0 00-1 1v16a1 1 0 001 1h10a1 1 0 001-1v-9', 'M14 3l4 4h-4V3z', 'M9.5 14h6M13 11.5l2.5 2.5-2.5 2.5'],

    // states
    check: ['M4 12.5l5.5 5.5L20 7'],
    arrowUp: ['M12 19V5', 'M6 11l6-6 6 6'],
    arrowDown: ['M12 5v14', 'M6 13l6 6 6-6'],
    alert: ['M12 8v5', 'M12 16.5h.01', 'M12 3l9 16H3l9-16z'],
    shield: ['M12 21s7-3.5 7-9V6l-7-3-7 3v6c0 5.5 7 9 7 9z'],
    plug: ['M9 3v6M15 3v6', 'M7 9h10v3a5 5 0 01-10 0V9z', 'M12 17v4'],
    palette: ['M12 21a9 9 0 110-18c5 0 9 3.6 9 8 0 2.2-1.8 3.5-4 3.5h-1.5a2 2 0 00-1.4 3.4A1.8 1.8 0 0112 21z', 'M7.5 12h.01M10 8.5h.01M14.5 8.5h.01'],
    rocket: ['M5 15c-1.5 1.5-2 6-2 6s4.5-.5 6-2', 'M14.5 4.5C17 2 21 3 21 3s1 4-1.5 6.5L13 16l-5-5 6.5-6.5z', 'M12.5 10.5l1 1'],
    eye: ['M2 12s3.6-6.5 10-6.5S22 12 22 12s-3.6 6.5-10 6.5S2 12 2 12z', 'M12 15a3 3 0 100-6 3 3 0 000 6z'],
    eyeOff: ['M3 3l18 18', 'M10.6 6.1A9.6 9.6 0 0112 6c6.4 0 10 6 10 6a17 17 0 01-3.4 4', 'M6.3 8.2A16.6 16.6 0 002 12s3.6 6.5 10 6.5c1.7 0 3.2-.4 4.5-1', 'M9.9 9.9a3 3 0 004.2 4.2'],
    key: ['M14.5 9.5a4.5 4.5 0 10-4 4.47L9 15.5H7v2H5v2H2.5v-2.6l6.6-6.6a4.5 4.5 0 015.4-.8z', 'M16 7h.01'],
    info: ['M12 21a9 9 0 100-18 9 9 0 000 18z', 'M12 11v5', 'M12 7.5h.01']
};

const DEFAULT_SIZE = 16;

export default class PayforceIcon extends LightningElement {
    @api name;
    @api size = DEFAULT_SIZE;
    @api alternativeText;

    get paths() {
        const set = ICONS[this.name];
        if (!set) {
            return [];
        }
        return set.map((d, i) => ({ key: `${this.name}-${i}`, d }));
    }

    get svgStyle() {
        const s = Number(this.size) || DEFAULT_SIZE;
        return `width:${s}px;height:${s}px`;
    }

    /** Decorative unless the caller supplies text, in which case it is announced. */
    get isDecorative() {
        return !this.alternativeText;
    }

    get role() {
        return this.isDecorative ? 'presentation' : 'img';
    }
}