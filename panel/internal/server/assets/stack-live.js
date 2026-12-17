(() => {
    const selector = 'section[aria-labelledby="components"]';
    let timer, pending = false;
    async function refresh() {
        clearTimeout(timer);
        if (pending || document.hidden) return;
        pending = true;
        const controller = new AbortController();
        const deadline = setTimeout(() => controller.abort(), 8000);
        try {
            const response = await fetch("/stack", { cache: "no-store", signal: controller.signal });
            if (response.redirected || response.status === 403) {
                location.replace("/stack");
                return;
            }
            if (!response.ok) throw new Error();
            const page = new DOMParser().parseFromString(await response.text(), "text/html");
            const next = page.querySelector(selector);
            const current = document.querySelector(selector);
            if (!next || !next.querySelector("#service-check")) throw new Error();
            const focused = current.contains(document.activeElement) && document.activeElement.getAttribute("href");
            const check = document.getElementById("service-check");
            check.textContent = next.querySelector("#service-check").textContent;
            if (!current.isEqualNode(next)) {
                current.replaceWith(next);
                if (focused) {
                    const link = Array.from(next.querySelectorAll("a")).find(a => a.getAttribute("href") === focused);
                    link?.focus({ preventScroll: true });
                }
            }
        } catch {
            document.getElementById("service-check").textContent = "Connection interrupted. Showing previous states until the next check.";
        } finally {
            clearTimeout(deadline);
            pending = false;
            if (!document.hidden) timer = setTimeout(refresh, 3000);
        }
    }
    document.addEventListener("visibilitychange", refresh);
    window.addEventListener("pageshow", event => { if (event.persisted) refresh(); });
    timer = setTimeout(refresh, 3000);
})();
