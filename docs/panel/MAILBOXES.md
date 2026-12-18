# Give a hosting user access to a mailbox

On the tenant HTTPS origin, **Manage mailboxes** lists enabled mailboxes assigned
to the signed-in hosting account. Each mailbox shows the aliases that currently
deliver to it, including aliases on other hosted domains. A separate password
grant lets the customer rotate that mailbox's IMAP and SMTP submission credential.
The hosting account's panel login has its own password and recovery procedure.
[Core mail commands](../MAIL.md#domains-accounts-and-addresses) · [Panel account recovery](ACCOUNT_ACCESS.md)

## Enroll an existing mailbox

1. Install the managed mailer and create the mailbox through the operator CLI.
   Verify the customer assignment using the provider's account records. The
   mailbox service UID is shared across customers. A site's Unix owner or a
   matching domain name cannot establish the mailbox assignment.
   Record ownership for plan accounting with
   `lemperctl mail account assign ADDRESS --hosting-user=LOGIN`, or supply
   `--hosting-user=LOGIN` when creating the mailbox. Once it has an owner,
   the panel binding must identify that login and UID. [Mail plan limits](../HOSTING.md#limit-managed-mailboxes-and-aliases)
2. Read the mailbox's current incarnation from the root-only ID table. The command
   prints the non-secret ID for just this address.

   ```bash
   sudo awk -F '\t' '$1 == "sales@example.net" {print $2}' /etc/lemper-mail/current/mailbox-ids
   ```

   Each ID is 32 lowercase hexadecimal characters. For an installation upgraded
   from an earlier core, the next successful mail configuration publication creates
   the table. Until then the panel withholds mailbox grants. For example, an
   operator can reconcile an **already enabled** mailbox with
   `sudo lemperctl mail account edit sales@example.net --enable`. This reloads
   mail and can disconnect its sessions. Mailbox edits preserve its ID. Deleting
   and recreating the address assigns a new one.
3. In the `resources` array of `/etc/lemper/panel/current-bindings.json`, record
   the independently verified owner, address and actual ID. Here `customer-01`
   is an existing hosting subject with a verified login and UID.

   ```json
   {"id":"mail-sales","kind":"mailbox","key":"sales@example.net","owner":"customer-01","incarnation":"0123456789abcdef0123456789abcdef"}
   ```

4. Grant the required actions in the `resources` array of
   `/etc/lemper/panel/enrollments.json`. Use only `mailbox.read` for a customer
   who should see the mailbox and its aliases. Password rotation requires both actions.

   ```json
   {"id":"mail-sales","kind":"mailbox","key":"sales@example.net","owner":"customer-01","generation":1,"actions":["mailbox.read","mailbox.password.rotate"]}
   ```

5. Keep both files owned by root with mode `0600`. Publish the inventory and
   sign in as the customer. Revocation takes effect on the next mailbox request
   once the private enrollment or binding is withdrawn. Advance the grant
   generation and republish after a transfer, regrant or change of actions.
   Verify a recreated mailbox before recording its new incarnation.

   ```bash
   sudo /opt/lemper/current/scripts/panel_publish_inventory.sh
   ```

## Alias reassignment

An operator who has verified authority for the alias source and its destination
changes the route with `lemperctl mail alias edit`. Both customers see the new
assignment the next time they open **Manage mailboxes**, even in existing
sessions. Mailbox provisioning, alias routing and domain management use the core CLI.
Moving the alias to another owner's mailbox requires an available alias slot on
the destination plan.
[Mail routing examples](../MAIL.md#domains-accounts-and-addresses)

## Password rotation and recovery

Choose a password of 12–511 UTF-8 bytes, including spaces, except CR, LF and NUL.
The upper limit matches the host's SHA512-CRYPT encoder. A reviewed
form identifies the enrolled mailbox, grant generation, mail configuration revision
and request. Any intervening core mail publication can make the form stale. Open
the mailbox list again to review the current assignment before submitting a new change.

The root adapter updates the account table and Dovecot passdb in one immutable
generation, atomically selects it, reloads Dovecot, flushes the mailbox's auth
cache and disconnects its sessions. Reconnect mail clients with the new password.
If the panel cannot confirm completion, retry the same form with the originally
chosen password. A prepared request resumes its recorded candidate. An applied
request returns its recorded result while that candidate is current. A later
generation or revoked authority prevents an old request from replacing newer state.

Root can inspect the latest receipt at
`/var/lib/lemper-panel-mail/INSTALLATION-ID/MAILBOX-ID.json`. It contains the
subject, mailbox ID, grant generation, address, review revision, request ID,
previous and candidate generation paths, and `prepared` or `applied` state.
The password travels to the encoder on stdin. Credentials and verifiers are
excluded from the receipt and HTTP responses. If a rotation remains unconfirmed,
check the selected generation with `readlink /etc/lemper-mail/current`, the
Dovecot unit and the original request ID. After restoring service, use the same
form, or have the operator set a fresh password with `lemperctl mail account edit`
using protected password input. Manually pointing the selector backwards can
revert other customers' mail changes.

Each rotation retains a protected mail generation, including the previous
credential verifier. Include generation storage in the operator's existing
mail backup and retention policy. [Mail recovery](../MAIL.md#operations-backup-and-recovery)
