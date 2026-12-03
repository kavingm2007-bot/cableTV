# Smart Cable TV & Broadband Platform (v14)

## v14.2: Vercel deployment
- `api/[...path].js` + `api/_lib/app.js` are the Vercel serverless API (same code the local server uses). `vercel.json` sends `/` to the welcome page.
- Vercel environment variables: `ADMIN_USERNAME`, `ADMIN_PASSWORD`, `ADMIN_RECOVERY_CODE`, and (optional) `SESSION_SECRET`.
- Customer and staff accounts need a database on Vercel: add **Upstash Redis** from Vercel Storage (it sets `KV_REST_API_URL` and `KV_REST_API_TOKEN`). Locally they still go to `env/*.json`.

## v14.1 additions
- **Run**: `npm start`, or double-click `start.bat` (Windows) / `start.sh`. The browser opens at http://localhost:3000. Do not open the .html files directly, sign-in needs the server.
- **Staff accounts**: the admin creates them (name, mobile, area, username, password). They are stored hashed in `env/staff.json` (Staff 1, Staff 2, ...), separate from admin and customers. Staff sign in from the same Sign in box and land on their own dashboard.
- **Payments reach the area staff**: when a customer submits a payment screenshot, the staff who handles the customer's area and the admin are notified.

## What changed in v14 (login, optional installation, QR payment; nothing else touched)
- **Run it**: `node backend/server.js`, then open http://localhost:3000 (no packages to install). The pages now need this server for sign-in.
- **Admin login**: username and password live only in `env/admin.env` (server side, never sent to any page). Change them there and restart. `ADMIN_RECOVERY_CODE` in the same file is used by "Forgot password" on the admin sign-in.
- **Customer login**: sign in, or Create account (username + password + details). Passwords are stored hashed in `env/customers.json`, a separate store from the admin file. Both files are in `.gitignore`.
- **Show password** and **Forgot password** on every sign-in. Customer reset needs the registered mobile and email (real SMS/email OTP needs a provider, see below).
- **Installation is optional**: an account can be created without it, and then nobody is notified. Admin and area staff are notified only when the customer sends installation details (in the form, or from the Installation card on their dashboard).
- **Payment**: Razorpay-style UPI / card sheet removed. The sheet shows one QR code (demo) and a card to upload a payment screenshot with the amount paid. The bill turns **Paid** when the amount covers the due, otherwise it stays **Unpaid** with the balance shown. Customer, admin and area staff are notified. The screenshot is not checked automatically; the admin should confirm it against the bank.
- Staff sign-in is not built yet (accounts are created by the admin). Existing sample records, plans, requests and dashboards are unchanged.

# (v13 notes below)

## What changed in v13 (preview / front-end only; SQL migrations unchanged)
- **Clear blue background** with white brand text; area staff, My requests and Notifications sit in one tight column.
- **Payment notifications go to everyone**: customer, admin and the area staff.
- **Failed payment**: the customer is told the amount is being refunded, admin and staff are notified, the bill stays unpaid, and the pay sheet stays open with **Pay again**. The sheet has a demo switch to test this. In the preview the refund is only a notification; real refunds come from Razorpay or the bank once the payment Edge Function exists.

# (v12 notes below)

## What changed in v12 (preview / front-end only; SQL migrations unchanged)
- **Less gap on the customer screen**: Your area staff, My requests and Notifications now sit together in a tight stack. My requests still shows the latest two with **Show all (N)** for the full history.
- **Notifications moved up**: on Customer, Admin and Staff screens the Notifications card is now near the top (Admin and Staff: right under Customer requests). Each role still has its own list (the bell box is unchanged).
- **3D and hover effects**: cards lift and tilt slightly under the mouse, rows highlight, and the page has a slowly moving pink-violet background. Motion is off for people who ask for reduced motion, and tilt is off on touch screens.
- **Buttons**: raised 3D buttons that press down when tapped, with a clear focus ring.
- **Background is blue**. A payment now sends a notification to the **admin and the area staff** as well as the customer.
- **Pay Now opens a payment sheet**: UPI (GPay, PhonePe, BHIM, or any UPI ID) and Card (name, number, expiry, CVV, checked on the page). This is a demo: no money moves and nothing is stored. Real payments need the Razorpay Edge Function (still "Next" below).


## What changed in v11 (preview / front-end only; SQL migrations unchanged)
- **Pie charts**: tapping a slice, legend row or area row now opens a popup box over the page with the details (paid / not paid, area-wise, customer list). No more scrolling down and back up. Close with the X, a tap outside, or Esc.
- **Customer requests now reach admin and staff**: requests are kept in one shared stored state (before, they lived only in the page memory, and the staff request list was hidden). Admin and the area staff see the request at once, with a badge on the tab and a live alert when it arrives from another tab.
- **Accepted is shown to everyone**: when the admin accepts (or rejects), the customer and the area staff see Accepted / Rejected, with the action for staff.
- **Registrations reach the area staff more reliably**: area names are matched loosely (e.g. "Anna Nagar, Chennai" matches the Anna Nagar staff), and a registration in an area no staff owns yet is shown to staff instead of being dropped.
- **Separate notifications per role**: the numbers on the Staff / Admin tabs are gone. A 🔔 bell in the header opens that role's own notification box (Admin, Staff, Customer each have their own list, their own "New" marks and their own unread count). Admin's box also lists the requests waiting for a decision with Accept / Reject buttons; Staff and Customer boxes list the requests with Pending / Accepted / Rejected.
- The Customer requests card now sits at the top of the Admin and Staff screens, not at the bottom.
- **Customer screen**: notifications show only that customer's own (request sent, accepted / rejected, payment). The "request sent" notice now shows its real status instead of staying on "Waiting". Wi-Fi plan Apply, cable Apply for this plan and Cancel plan now send real requests to the admin and area staff (they were only a toast before). Pay Now (demo) gives the customer a payment notification.
- **Smaller boxes**: "Your area staff" is a compact one-row box. "My requests" is small: it shows the latest two, or a one-line empty state, and **Show all (N)** expands the full history (Show less collapses it).
- Status wording is now Pending / Accepted / Rejected in the preview.
- The database already notifies admin, assigned staff and customer for requests (migration 0002, tests pass), so no migration was added.

## Status (honest)
| Area | State |
|---|---|
| Schema, RLS, roles, immutable payments, billing ledger, notification dedupe | **Migration 0001 runs on PostgreSQL 16** (with Supabase stand-ins for `auth`); not yet run on a live Supabase project |
| Registration flow: approval, staff area queue, installation -> subscriber, customer requests, notifications | **Migration 0002 runs; `tests/registration_flow.sql` passes** |
| SQL tests | `tests/carry_forward.sql` and `tests/registration_flow.sql` pass after 0001 and 0002 |
| Edge Functions (admin provisioning, staff creation, Razorpay order + webhook, cron) | Next |
| Frontend (customer / staff / admin dashboards) | Next |
| Email / SMS / WhatsApp | Needs provider credentials |

## Required environment variables (server-side only, never in frontend)
- `SUPABASE_URL`, `SUPABASE_ANON_KEY` (frontend OK), `SUPABASE_SERVICE_ROLE_KEY` (server only)
- `ADMIN_BOOTSTRAP_EMAIL`, `ADMIN_BOOTSTRAP_PASSWORD` (used once by the provisioning script)
- `RAZORPAY_KEY_ID`, `RAZORPAY_KEY_SECRET`, `RAZORPAY_WEBHOOK_SECRET` (test keys in dev)
- Email: e.g. `RESEND_API_KEY`; SMS/WhatsApp: provider key (MSG91 / Twilio)

## Setup
1. Create a Supabase project. Run `supabase/migrations/0001_core_schema.sql`, then `0002_registration_flow.sql`.
2. Run `supabase/tests/carry_forward.sql` and `supabase/tests/registration_flow.sql` on a scratch project; every check should pass.
3. Set `tariff_rules` (channel price cap, base package cap) from the current TRAI order.
4. Schedule `select generate_due_invoices();` daily via pg_cron or an Edge Function cron.

## Design notes
- Balance is derived from a ledger: charges (invoices) minus successful payments plus adjustments. It is never overwritten.
- `payments` is append-only: no INSERT/UPDATE/DELETE grants for API roles, plus triggers that block UPDATE/DELETE/TRUNCATE for everyone, including service_role. Inserts only happen through `record_payment()` (service_role).
- Roles are forced to CUSTOMER at signup; role changes only via service_role.
- Creating an account is not a subscription. Submitting the registration notifies the admin and the area staff (migration 0002), but the customer is counted and listed in admin/staff dashboards only after installation is done (`INSTALLATION_COMPLETED` or `ACTIVE`, exposed as the `subscribers` view).
