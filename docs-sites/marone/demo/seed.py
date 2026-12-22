"""Made-up data for recording the Marone user guide (CHW-113). Demo sites only: docs.localhost.

Run from the bench's sites folder (dev/docs-site.sh pipes it in):
    DOCS_SITE=docs.localhost DOCS_DEMO_PASSWORD=... ../env/bin/python - < seed.py

Everything is fictional ("Exemple"). Safe to run again: masters are reused, documents are made
once (kept in the default "docs_guide_demo"), and the items of the import flow are removed so the
recording can import them again.
"""

import json
import os

import frappe
from frappe.utils import add_days, nowdate
from frappe.utils.password import update_password

SITE = os.environ.get("DOCS_SITE", "docs.localhost")
if not SITE.endswith(".localhost"):
	raise SystemExit("seed.py only runs on a *.localhost demo site")
PASSWORD = os.environ["DOCS_DEMO_PASSWORD"]

frappe.init(site=SITE)
frappe.connect()
frappe.set_user("Administrator")

COMPANY = frappe.get_all("Company", pluck="name")[0]
ABBR = frappe.db.get_value("Company", COMPANY, "abbr")
STATE = "docs_guide_demo"
done = json.loads(frappe.db.get_default(STATE) or "{}")

USERS = {
	"proprietaire": ("Propriétaire", "Demo", "Propriétaire"),
	"direction": ("Direction", "Demo", "Direction"),
	"gestionnaire": ("Gestionnaire", "Demo", "Gestionnaire"),
	"commercial": ("Commercial", "Demo", "Commercial"),
	"magasinier": ("Magasinier", "Demo", "Magasinier"),
	"comptable": ("Comptable", "Demo", "Comptable"),
}


def ensure(doctype, name, data):
	if frappe.db.exists(doctype, name):
		return frappe.get_doc(doctype, name)
	return frappe.get_doc({"doctype": doctype, **data}).insert(ignore_permissions=True)


def root(doctype):
	field = "parent_" + frappe.scrub(doctype)
	return frappe.db.get_value(doctype, {"is_group": 1, field: ["in", ["", None]]}, "name")


def step(key, fn):
	if key in done and frappe.db.exists(done[key][0], done[key][1]):
		return frappe.get_doc(done[key][0], done[key][1])
	doc = fn()
	done[key] = [doc.doctype, doc.name]
	frappe.db.set_default(STATE, json.dumps(done))
	frappe.db.commit()
	return doc


# ---- users: one per role, with the role matrix profile ---------------------------------------
for key, (profile, first, last) in USERS.items():
	email = f"demo.{key}@example.com"
	if not frappe.db.exists("User", email):
		frappe.get_doc(
			{
				"doctype": "User",
				"email": email,
				"first_name": first,
				"last_name": last,
				"send_welcome_email": 0,
				"language": "fr",
				"role_profiles": [{"role_profile": profile}],
			}
		).insert(ignore_permissions=True)
	update_password(email, PASSWORD)
frappe.db.commit()

# ---- masters ---------------------------------------------------------------------------------
for uom in ("Unité", "Carton"):
	ensure("UOM", uom, {"uom_name": uom})
for group in ("Colorants Hydrosolubles", "Spray Pearl"):
	ensure("Item Group", group, {"item_group_name": group, "parent_item_group": root("Item Group")})
ensure(
	"Supplier Group",
	"Import",
	{"supplier_group_name": "Import", "parent_supplier_group": root("Supplier Group")},
)
wh_parent = frappe.db.get_value("Warehouse", {"company": COMPANY, "is_group": 1}, "name")
for wh in ("Wilaya", "Tutta"):
	ensure(
		"Warehouse",
		f"{wh} - {ABBR}",
		{"warehouse_name": wh, "company": COMPANY, "parent_warehouse": wh_parent},
	)
WH_MAIN, WH_SHOP = f"Wilaya - {ABBR}", f"Tutta - {ABBR}"

SELLING = "Vente standard"
ensure(
	"Price List",
	SELLING,
	{"price_list_name": SELLING, "selling": 1, "buying": 0, "currency": "MAD", "enabled": 1},
)
frappe.db.set_single_value("Selling Settings", "selling_price_list", SELLING)
if not frappe.db.exists("Currency Exchange", {"from_currency": "EUR", "to_currency": "MAD"}):
	frappe.get_doc(
		{
			"doctype": "Currency Exchange",
			"from_currency": "EUR",
			"to_currency": "MAD",
			"exchange_rate": 10.8,
			"date": add_days(nowdate(), -60),
			"for_buying": 1,
			"for_selling": 1,
		}
	).insert(ignore_permissions=True)

supplier = ensure(
	"Supplier",
	"Fournisseur Exemple Europe",
	{
		"supplier_name": "Fournisseur Exemple Europe",
		"supplier_group": "Import",
		"default_currency": "EUR",
		"country": "Italy",
	},
)
customer = ensure(
	"Customer",
	"Pâtisserie Exemple Tétouan",
	{
		"customer_name": "Pâtisserie Exemple Tétouan",
		"customer_group": frappe.db.get_value("Customer Group", {"is_group": 0}, "name"),
		"territory": frappe.db.get_value("Territory", {"is_group": 0}, "name"),
		"customer_type": "Company",
		"default_price_list": SELLING,
		"credit_limits": [{"company": COMPANY, "credit_limit": 10000}],
	},
)

ITEMS = [
	("DEMO-COL-ROUGE", "Colorant Exemple Rouge 50 g", "Colorants Hydrosolubles", 45, 2.5, 27),
	("DEMO-SPRAY-OR", "Spray Exemple Or 100 ml", "Spray Pearl", 120, 6.0, 64.8),
]
for code, name, group, sell, _buy, _cost in ITEMS:
	ensure(
		"Item",
		code,
		{
			"item_code": code,
			"item_name": name,
			"item_group": group,
			"stock_uom": "Unité",
			"is_stock_item": 1,
			"include_item_in_manufacturing": 0,
			"uoms": [{"uom": "Unité", "conversion_factor": 1}, {"uom": "Carton", "conversion_factor": 24}],
		},
	)
	item = frappe.get_doc("Item", code)
	if not any(d.company == COMPANY for d in item.item_defaults):
		item.append("item_defaults", {"company": COMPANY, "default_warehouse": WH_MAIN})
		item.save(ignore_permissions=True)
	if not frappe.db.exists("Item Price", {"item_code": code, "price_list": SELLING}):
		frappe.get_doc(
			{"doctype": "Item Price", "item_code": code, "price_list": SELLING, "price_list_rate": sell}
		).insert(ignore_permissions=True)

# Items of the import flow: removed so the recording imports them again.
for code in frappe.get_all("Item", {"item_code": ["like", "DEMO-IMP-%"]}, pluck="name"):
	try:
		frappe.delete_doc("Item", code, ignore_permissions=True)
	except Exception:
		pass
frappe.db.commit()

# ---- documents -------------------------------------------------------------------------------
from erpnext.accounts.doctype.payment_entry.payment_entry import get_payment_entry  # noqa: E402
from erpnext.buying.doctype.purchase_order.purchase_order import make_purchase_receipt  # noqa: E402
from erpnext.selling.doctype.quotation.quotation import make_sales_order  # noqa: E402
from erpnext.selling.doctype.sales_order.sales_order import make_delivery_note  # noqa: E402
from erpnext.stock.doctype.delivery_note.delivery_note import make_sales_invoice, make_sales_return  # noqa: E402
from erpnext.stock.doctype.purchase_receipt.purchase_receipt import make_purchase_invoice  # noqa: E402


def opening():
	d = frappe.get_doc(
		{
			"doctype": "Stock Reconciliation",
			"company": COMPANY,
			"purpose": "Opening Stock",
			"posting_date": add_days(nowdate(), -40),
			"set_posting_time": 1,
			"expense_account": frappe.db.get_value(
				"Account", {"company": COMPANY, "account_type": "Temporary", "is_group": 0}, "name"
			),
			"items": [
				{"item_code": c, "warehouse": WH_MAIN, "qty": q, "valuation_rate": cost}
				for (c, _n, _g, _s, _b, cost), q in zip(ITEMS, (300, 120))
			],
		}
	).insert(ignore_permissions=True)
	d.submit()
	return d


step("opening", opening)


def purchase_order(days, qtys, due):
	d = frappe.get_doc(
		{
			"doctype": "Purchase Order",
			"company": COMPANY,
			"supplier": supplier.name,
			"currency": "EUR",
			"conversion_rate": 10.8,
			"transaction_date": add_days(nowdate(), days),
			"schedule_date": add_days(nowdate(), due),
			"set_warehouse": WH_MAIN,
			"items": [
				{"item_code": c, "qty": q, "rate": b, "schedule_date": add_days(nowdate(), due)}
				for (c, _n, _g, _s, b, _c), q in zip(ITEMS, qtys)
			],
		}
	).insert(ignore_permissions=True)
	d.submit()
	return d


po = step("po", lambda: purchase_order(-20, (200, 50), -5))


def pr():
	d = make_purchase_receipt(po.name)
	d.posting_date = add_days(nowdate(), -5)
	d.set_posting_time = 1
	d.insert(ignore_permissions=True)
	d.submit()
	return d


pr_doc = step("pr", pr)


def pi():
	d = make_purchase_invoice(pr_doc.name)
	d.bill_no = "EX-2026-0412"
	d.bill_date = add_days(nowdate(), -6)
	d.insert(ignore_permissions=True)
	d.submit()
	return d


step("pi", pi)
po2 = step("po2", lambda: purchase_order(-10, (300, 100), 15))


def dossier():
	return frappe.get_doc(
		{
			"doctype": "Dossier Importation",
			"company": COMPANY,
			"status": "En dédouanement",
			"transport_mode": "Maritime",
			"port_chargement": "Gênes",
			"port_arrivee": "Tanger Med",
			"numero_bl_awb": "BL-EXEMPLE-0001",
			"numero_dum": "DUM-EXEMPLE-0001",
			"date_depart_prevue": add_days(nowdate(), -25),
			"date_arrivee_prevue": add_days(nowdate(), 8),
			"articles": [
				{
					"purchase_order": po2.name,
					"purchase_order_item": i.name,
					"supplier": supplier.name,
					"item_code": i.item_code,
					"item_name": i.item_name,
					"qty": i.qty,
					"uom": i.uom,
					"conversion_factor": 1,
					"stock_qty": i.qty,
					"currency": "EUR",
					"rate": i.rate,
					"exchange_rate": 10.8,
				}
				for i in po2.items
			],
		}
	).insert(ignore_permissions=True)


step("dossier", dossier)


def quotation(qty_red, qty_or, days):
	d = frappe.get_doc(
		{
			"doctype": "Quotation",
			"company": COMPANY,
			"quotation_to": "Customer",
			"party_name": customer.name,
			"transaction_date": add_days(nowdate(), days),
			"valid_till": add_days(nowdate(), 27),
			"selling_price_list": SELLING,
			# Prices given here: a document inserted from code does not fetch them from the list.
			"items": [
				{"item_code": "DEMO-COL-ROUGE", "qty": qty_red, "price_list_rate": 45, "rate": 45},
				{"item_code": "DEMO-SPRAY-OR", "qty": qty_or, "price_list_rate": 120, "rate": 120},
			],
		}
	).insert(ignore_permissions=True)
	d.submit()
	return d


def sales_chain(key, qty_red, qty_or, days, pay):
	qt = step(f"{key}_qt", lambda: quotation(qty_red, qty_or, days))

	def so():
		d = make_sales_order(qt.name)
		d.delivery_date = add_days(nowdate(), 2)
		d.set_warehouse = WH_MAIN
		for row in d.items:
			row.warehouse = WH_MAIN
		d.insert(ignore_permissions=True)
		d.submit()
		return d

	so_doc = step(f"{key}_so", so)
	dn_doc = step(f"{key}_dn", lambda: _submit(make_delivery_note(so_doc.name)))
	si_doc = step(f"{key}_si", lambda: _submit(make_sales_invoice(dn_doc.name)))
	if pay:

		def payment():
			d = get_payment_entry("Sales Invoice", si_doc.name)
			from erpnext.accounts.doctype.sales_invoice.sales_invoice import get_bank_cash_account

			d.mode_of_payment = "Espèces" if frappe.db.exists("Mode of Payment", "Espèces") else "Cash"
			# In code, the mode does not move the money to its account as the form does.
			d.paid_to = get_bank_cash_account(d.mode_of_payment, COMPANY)["account"]
			d.insert(ignore_permissions=True)
			d.submit()
			return d

		step(f"{key}_pay", payment)
	return dn_doc


def _submit(doc):
	doc.insert(ignore_permissions=True)
	doc.submit()
	return doc


dn1 = sales_chain("v1", 24, 6, -6, pay=True)
sales_chain("v2", 12, 3, -3, pay=False)


def ret():
	d = make_sales_return(dn1.name)
	for row in d.items:
		row.qty = -2 if row.item_code == "DEMO-COL-ROUGE" else 0
	d.items = [r for r in d.items if r.qty]
	return _submit(d)


step("return_dn", ret)


# One starting document per flow, so a flow does not depend on the one recorded before it.
def open_order():
	qt = quotation(10, 2, -2)
	d = make_sales_order(qt.name)
	d.delivery_date = add_days(nowdate(), 3)
	d.set_warehouse = WH_MAIN
	for row in d.items:
		row.warehouse = WH_MAIN
	return _submit(d)


open_so = step("open_so", open_order)


def open_delivery():
	qt = quotation(8, 2, -1)
	d = make_sales_order(qt.name)
	d.delivery_date = add_days(nowdate(), 1)
	d.set_warehouse = WH_MAIN
	for row in d.items:
		row.warehouse = WH_MAIN
	so = _submit(d)
	return _submit(make_delivery_note(so.name))


open_dn = step("open_dn", open_delivery)
if open_dn.per_billed >= 100:  # invoiced by an earlier recording of « Facture »: a new BL for the next one
	open_dn = open_delivery()
	done["open_dn"] = [open_dn.doctype, open_dn.name]
	frappe.db.set_default(STATE, json.dumps(done))
	frappe.db.commit()


def transfer():
	return _submit(
		frappe.get_doc(
			{
				"doctype": "Stock Entry",
				"company": COMPANY,
				"stock_entry_type": "Material Transfer",
				"from_warehouse": WH_MAIN,
				"to_warehouse": WH_SHOP,
				"items": [
					{"item_code": "DEMO-SPRAY-OR", "qty": 10, "s_warehouse": WH_MAIN, "t_warehouse": WH_SHOP}
				],
			}
		)
	)


step("transfer", transfer)


def count():
	return frappe.get_doc(
		{
			"doctype": "Stock Reconciliation",
			"company": COMPANY,
			"purpose": "Stock Reconciliation",
			"items": [{"item_code": "DEMO-COL-ROUGE", "warehouse": WH_MAIN, "qty": 175}],
		}
	).insert(ignore_permissions=True)


step("count_draft", count)


def big_order():
	"""A draft order above the customer's credit limit, for the approval step."""
	return frappe.get_doc(
		{
			"doctype": "Sales Order",
			"company": COMPANY,
			"customer": customer.name,
			"transaction_date": nowdate(),
			"delivery_date": add_days(nowdate(), 5),
			"set_warehouse": WH_MAIN,
			"selling_price_list": SELLING,
			"items": [
				{
					"item_code": "DEMO-COL-ROUGE",
					"qty": 250,
					"price_list_rate": 45,
					"rate": 45,
					"warehouse": WH_MAIN,
					"delivery_date": add_days(nowdate(), 5),
				}
			],
		}
	).insert(ignore_permissions=True)


big = step("big_order_draft", big_order)
if big.docstatus != 0:  # submitted by an earlier recording: a new draft for the next one
	big = big_order()
	done["big_order_draft"] = [big.doctype, big.name]
	frappe.db.set_default(STATE, json.dumps(done))

# A client billed once a week (flow « Facturer plusieurs BL »): three delivered orders not invoiced
# yet. The recording invoices them, so each run tops them up to three and drops the draft invoices
# an earlier recording left.
weekly = ensure(
	"Customer",
	"Boulangerie Exemple Martil",
	{
		"customer_name": "Boulangerie Exemple Martil",
		"customer_group": frappe.db.get_value("Customer Group", {"is_group": 0}, "name"),
		"territory": frappe.db.get_value("Territory", {"is_group": 0}, "name"),
		"customer_type": "Company",
		"default_price_list": SELLING,
	},
)
if weekly.get("mode_facturation") != "Périodique":
	weekly.mode_facturation = "Périodique"
	weekly.periode_facturation = "Hebdomadaire"
	weekly.save(ignore_permissions=True)

for name in frappe.get_all("Sales Invoice", filters={"customer": weekly.name, "docstatus": 0}, pluck="name"):
	frappe.delete_doc("Sales Invoice", name, ignore_permissions=True, force=True)


VAT_TEMPLATE = frappe.db.get_value(
	"Sales Taxes and Charges Template", {"company": COMPANY, "is_default": 1, "disabled": 0}, "name"
)


def weekly_delivery(days, qty_red, qty_or):
	from erpnext.controllers.accounts_controller import get_taxes_and_charges

	when = add_days(nowdate(), days)
	so = _submit(
		frappe.get_doc(
			{
				"doctype": "Sales Order",
				"company": COMPANY,
				"customer": weekly.name,
				"transaction_date": when,
				"delivery_date": when,
				"set_warehouse": WH_MAIN,
				"selling_price_list": SELLING,
				# TVA as the form adds it: a document inserted from code does not fetch the template.
				"taxes_and_charges": VAT_TEMPLATE,
				"taxes": get_taxes_and_charges("Sales Taxes and Charges Template", VAT_TEMPLATE) if VAT_TEMPLATE else [],
				"items": [
					{"item_code": "DEMO-COL-ROUGE", "qty": qty_red, "price_list_rate": 45, "rate": 45, "warehouse": WH_MAIN, "delivery_date": when},
					{"item_code": "DEMO-SPRAY-OR", "qty": qty_or, "price_list_rate": 120, "rate": 120, "warehouse": WH_MAIN, "delivery_date": when},
				],
			}
		)
	)
	dn = make_delivery_note(so.name)
	dn.set_posting_time = 1
	dn.posting_date = when
	return _submit(dn)


unbilled = frappe.get_all(
	"Delivery Note",
	filters={"customer": weekly.name, "docstatus": 1, "is_return": 0, "per_billed": ["<", 100]},
	pluck="name",
)
for days, qty_red, qty_or in [(-6, 12, 2), (-4, 6, 1), (-1, 10, 3)][len(unbilled) :]:
	weekly_delivery(days, qty_red, qty_or)

# Legal mentions of the printed invoice (morocco_localization): made-up identifiers, the TVA
# accounts, a payment mode and the late-payment mention, so validating an invoice in a recording
# does not end on « Mentions légales manquantes ».
FAKE_IDS = {
	COMPANY: {"registre_commerce": "12345", "identifiant_fiscal": "40000001", "taxe_professionnelle": "51000001", "ice": "001234567000089"},
	customer.name: {"registre_commerce": "23456", "identifiant_fiscal": "40000002", "ice": "002345678000012"},
	weekly.name: {"registre_commerce": "34567", "identifiant_fiscal": "40000003", "ice": "003456789000023"},
}
for doctype, name in (("Company", COMPANY), ("Customer", customer.name), ("Customer", weekly.name)):
	values = {f: v for f, v in FAKE_IDS[name].items() if frappe.get_meta(doctype).has_field(f) and not frappe.db.get_value(doctype, name, f)}
	if values:
		frappe.db.set_value(doctype, name, values)

if frappe.db.exists("DocType", "Morocco Localization Settings"):
	ml = frappe.get_single("Morocco Localization Settings")
	if not ml.get("comptes_tva"):
		link = next(df.fieldname for df in frappe.get_meta(ml.meta.get_field("comptes_tva").options).fields if df.fieldtype == "Link")
		accounts = frappe.get_all(
			"Sales Taxes and Charges",
			filters={"parenttype": "Sales Taxes and Charges Template", "parent": ["in", frappe.get_all("Sales Taxes and Charges Template", filters={"company": COMPANY}, pluck="name")]},
			pluck="account_head",
			distinct=True,
		)
		for account in accounts:
			ml.append("comptes_tva", {link: account})
	if not ml.get("mode_reglement_defaut"):
		ml.mode_reglement_defaut = "Chèque ou virement à 30 jours"
	if not ml.get("mentions_facture"):
		ml.mentions_facture = (
			"Tout retard de paiement entraîne des pénalités de retard au taux légal, conformément "
			"à la loi 69-21."
		)
	ml.save(ignore_permissions=True)
frappe.db.commit()

# Credit limit relative to what the customer already owes or has on order (recordings add orders):
# a normal order (about 2,000 MAD) passes, the big draft order (about 13,500 MAD) needs the Direction.
from erpnext.selling.doctype.customer.customer import get_customer_outstanding  # noqa: E402

exposure = get_customer_outstanding(customer.name, COMPANY, ignore_outstanding_sales_order=False)
frappe.db.set_value(
	"Customer Credit Limit", {"parent": customer.name, "company": COMPANY}, "credit_limit", round(exposure) + 6000
)

frappe.db.commit()
print(json.dumps(done, ensure_ascii=False))
frappe.destroy()
