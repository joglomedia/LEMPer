import { expect, test } from "bun:test";

const source = await Bun.file(new URL("./assets/upload-progress.js", import.meta.url)).text();
const runUploadScript = new Function("document", "window", "XMLHttpRequest", "FormData", source);
const origin = "https://panel.test";
const query = "?generation=8&path=docs%2Fassets&site=pilot-site";

function events() {
    const listeners = new Map();
    return {
        addEventListener(name, listener) { listeners.set(name, listener); },
        emit(name, event = {}) { listeners.get(name)?.(event); },
    };
}

function setup({ supportsUpload = true, action = origin + "/upload" + query, hash = "" } = {}) {
    const file = { disabled: false };
    const button = { disabled: false, focus() { this.focused = true; } };
    const progress = { hidden: true, max: 100, removeAttribute(name) { delete this[name]; } };
    const status = { textContent: "", classList: new Set() };
    status.classList.remove = status.classList.delete;
    const completion = { focus() { this.focused = true; } };
    const controls = {
        'input[type="file"]': file,
        'button[type="submit"]': button,
        progress,
        '[role="status"]': status,
    };
    const form = {
        ...events(),
        action,
        querySelector: (selector) => controls[selector],
    };
    const document = { querySelector: () => form, getElementById: () => completion, body: {} };
    document.activeElement = document.body;

    const navigation = [];
    const window = {
        ...events(),
        location: { origin, hash, reload: () => navigation.push("reload") },
        history: { replaceState: (_, __, url) => navigation.push(url.href) },
    };
    const requests = [];
    class Request {
        constructor() {
            Object.assign(this, events());
            this.upload = supportsUpload ? events() : null;
            requests.push(this);
        }
        open(method, url) { this.opened = [method, url]; }
        send(body) { this.body = body; }
    }
    class FormData {
        constructor(target) {
            expect(target).toBe(form);
            expect(file.disabled).toBe(false);
            this.fields = [["csrf", "form-token"], ["file", file]];
        }
    }
    runUploadScript(document, window, Request, FormData);
    return {
        button, completion, file, navigation, progress, requests, status, window,
        submit() {
            const event = { defaultPrevented: false, preventDefault() { this.defaultPrevented = true; } };
            form.emit("submit", event);
            return event.defaultPrevented;
        },
    };
}

test("uploads the native form in order and reloads the refreshed folder after success", () => {
    const ui = setup();
    expect(ui.submit()).toBe(true);
    expect(ui.submit()).toBe(true);
    expect(ui.requests).toHaveLength(1);
    const [request] = ui.requests;
    expect(request.opened).toEqual(["POST", origin + "/upload" + query]);
    expect(request.body.fields.map(([name]) => name)).toEqual(["csrf", "file"]);
    expect(ui.button.disabled).toBe(true);
    expect(ui.progress.hidden).toBe(false);
    expect(ui.progress.value).toBeUndefined();
    request.upload.emit("progress", { lengthComputable: false });
    expect(ui.progress.value).toBeUndefined();
    request.upload.emit("progress", { lengthComputable: true, loaded: 2, total: 5 });
    expect(ui.progress.value).toBe(40);
    request.upload.emit("load");
    expect(ui.progress.value).toBe(100);
    expect(ui.status.textContent).toContain("Waiting for the server");
    expect(ui.navigation).toEqual([]);
    request.status = 200;
    request.responseURL = origin + "/files" + query;
    request.emit("load");
    expect(ui.status.textContent).toBe("File uploaded.");
    expect(ui.navigation).toEqual([origin + "/files" + query + "#upload-complete", "reload"]);
    const refreshed = setup({ hash: "#upload-complete" });
    refreshed.window.emit("pageshow");
    expect(refreshed.completion.focused).toBe(true);
});

test("shows a retryable error for HTTP failure, an unexpected redirect, or connection loss", () => {
    for (const [code, responsePath, match] of [
        [409, "/upload", "already exists"],
        [413, "/upload", "size limit"],
        [507, "/upload", "disk space"],
        [200, "/login", "could not be confirmed"],
        [0, "", "could not be confirmed"],
    ]) {
        const ui = setup();
        ui.submit();
        const [request] = ui.requests;
        request.status = code;
        request.responseURL = origin + responsePath;
        request.emit(code === 0 ? "error" : "load");
        expect(ui.status.textContent).toContain(match);
        expect(ui.status.classList.has("error")).toBe(true);
        expect(ui.progress.hidden).toBe(true);
        expect(ui.file.disabled).toBe(false);
        expect(ui.button.disabled).toBe(false);
        expect(ui.navigation).toEqual([]);
        expect(ui.submit()).toBe(true);
        expect(ui.requests).toHaveLength(2);
    }
});

test("leaves the native submit intact when upload progress is unavailable", () => {
    const ui = setup({ supportsUpload: false });
    expect(ui.submit()).toBe(false);
    expect(ui.requests[0].body).toBeUndefined();
    expect(ui.button.disabled).toBe(false);
    expect(ui.progress.hidden).toBe(true);
    const unrelated = setup({ action: "https://unrelated.test/upload" + query });
    expect(unrelated.submit()).toBe(false);
    expect(unrelated.requests).toHaveLength(0);
});
