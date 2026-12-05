package server

import "net/http"

func (h *accessHandler) tenantActionSession(w http.ResponseWriter, r *http.Request, post bool) (session, subject string, ok bool) {
	setHeaders(w, "'self'")
	w.Header().Set("Referrer-Policy", "no-referrer")
	if post && r.Method != http.MethodPost {
		methodNotAllowed(w, "POST")
		return "", "", false
	}
	if !post && r.Method != http.MethodGet && r.Method != http.MethodHead {
		methodNotAllowed(w, "GET, HEAD")
		return "", "", false
	}
	if r.URL.RawQuery != "" || r.URL.ForceQuery {
		requestError(w, http.StatusBadRequest)
		return "", "", false
	}
	if post && !sameOrigin(r) {
		requestError(w, http.StatusForbidden)
		return "", "", false
	}
	cookies := r.CookiesNamed(h.sessionName)
	if len(cookies) == 0 {
		tenantActionSignIn(w, r, post)
		return "", "", false
	}
	attempt, ok := h.reserve(w, r)
	if !ok {
		return "", "", false
	}
	session = cookieValue(cookies, 256)
	var err error
	subject, err = h.store.Session(session)
	if err != nil {
		setCookie(w, h.sessionName, "", -1)
		tenantActionSignIn(w, r, post)
		return "", "", false
	}
	attempt.succeeded()
	return session, subject, true
}

func tenantActionSignIn(w http.ResponseWriter, r *http.Request, post bool) {
	if post {
		requestError(w, http.StatusUnauthorized)
		return
	}
	http.Redirect(w, r, "/login", http.StatusSeeOther)
}

func (h *accessHandler) tenantSessionCurrent(w http.ResponseWriter, r *http.Request, session, subject string) bool {
	current, err := h.store.Session(session)
	if err != nil || current != subject {
		tenantActionSignIn(w, r, r.Method == http.MethodPost)
		return false
	}
	if !h.enrolled(subject) {
		requestError(w, http.StatusForbidden)
		return false
	}
	return true
}
