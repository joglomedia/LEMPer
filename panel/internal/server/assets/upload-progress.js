(() => {
    "use strict";

    const form = document.querySelector("[data-upload-form]");
    if (!form || typeof XMLHttpRequest !== "function" || typeof FormData !== "function") return;

    const action = new URL(form.action);
    if (action.origin !== window.location.origin || action.pathname !== "/upload") return;

    const files = new URL(action);
    files.pathname = "/files";
    const file = form.querySelector('input[type="file"]');
    const button = form.querySelector('button[type="submit"]');
    const progress = form.querySelector("progress");
    const status = form.querySelector('[role="status"]');
    if (!file || !button || !progress || !status) return;

    const completion = document.getElementById("upload-complete");
    if (window.location.hash === "#upload-complete" && completion) {
        // The browser resolves :target after deferred scripts on a reload.
        window.addEventListener("pageshow", () => completion.focus(), { once: true });
    }

    const errors = {
        400: "Check the file name and try again.",
        403: "Upload access is unavailable. Return to your site or sign in again.",
        404: "The folder is unavailable. Return to your site and select a folder again.",
        409: "A file with that name already exists or the folder changed. Refresh the folder before trying again.",
        413: "The file exceeds the upload size limit.",
        429: "Uploads are busy. Try again in a moment.",
        503: "Uploads are temporarily unavailable. Try again later.",
        507: "The upload exceeds the available disk space or file count.",
    };
    const uncertain = "The upload result could not be confirmed. Check the folder before trying again.";
    let busy = false;

    form.addEventListener("submit", (event) => {
        if (event.defaultPrevented) return;
        if (busy) {
            event.preventDefault();
            return;
        }

        const request = new XMLHttpRequest();
        if (!request.upload) return;

        // Serialize the native form before disabling its controls. FormData
        // preserves the CSRF field before the file and sets the MIME boundary.
        const body = new FormData(form);
        request.open("POST", action.href);

        const fail = (message) => {
            busy = file.disabled = button.disabled = false;
            progress.hidden = true;
            status.classList.add("error");
            status.textContent = message;
            if (document.activeElement === document.body) button.focus();
        };

        request.upload.addEventListener("progress", (event) => {
            if (event.lengthComputable && event.total > 0) {
                progress.value = Math.min(progress.max, progress.max * event.loaded / event.total);
            }
        });
        request.upload.addEventListener("load", () => {
            progress.value = progress.max;
            status.textContent = "File sent. Waiting for the server.";
        });
        request.addEventListener("load", () => {
            // XHR follows the existing 303. An unexpected response URL may
            // indicate a sign-in redirect rather than a completed upload.
            if (request.status !== 200 || request.responseURL !== files.href) {
                fail(errors[request.status] || uncertain);
                return;
            }

            status.textContent = "File uploaded.";
            const destination = new URL(files);
            destination.hash = "upload-complete";
            window.history.replaceState(null, "", destination);
            window.location.reload();
        });
        for (const name of ["error", "abort", "timeout"]) {
            request.addEventListener(name, () => fail(uncertain));
        }

        event.preventDefault();
        busy = file.disabled = button.disabled = true;
        if (completion) completion.hidden = true;
        progress.removeAttribute("value");
        progress.hidden = false;
        status.classList.remove("error");
        status.textContent = "Uploading file…";
        try {
            request.send(body);
        } catch {
            fail(uncertain);
        }
    });
})();
