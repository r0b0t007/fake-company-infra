# ADR 0002: A role matrix engine instead of exported permission fixtures

- Status: Proposed (2026-12-03)
- Date: 2026-12-03
- Linear: CHW-110
- Decider: Ahmed Chioua (Fake Company SARL)

## Context

Each client gets its own roles: who sells, who receives goods, who sees purchase costs. The first version for the first client was set on a test site and exported as fixtures: Role, Role Profile, Custom DocPerm for 46 DocTypes, Custom Role for 9 reports and 153 permlevel Property Setters. A review found these problems:

1. **Rows add up, removals never arrive.** ERPNext and HRMS create Custom DocPerm rows at install (`erpnext/setup/install.py`, `hrms/setup.py`). Exported rows have random names, so a fixture sync adds them next to the site's rows: rights add up, and a right taken out of the fixture stays on every site.
2. **Frozen permissions.** Frappe ignores a DocType's standard rights once it has one Custom DocPerm row. Rights that ERPNext adds or changes in a later version never reach those DocTypes.
3. **Hidden input fields are lost.** Frappe resets every field above level 0 to its default on a new document when the user cannot write that level, Table fields included (`Document.validate_higher_perm_levels`). With the taxes table and the header discount at a hidden level, a delivery note made by the warehouse lost its taxes and discount, and a purchase receipt lost its valuation charges.
4. **Child tables have many parents.** A child field's level is checked against the parent's rights. Sales Taxes and Charges belongs to the quotation, the order, the delivery note and the invoice. Rows given on two parents hid the amounts from everyone on the others.
5. **Report roles replaced.** A Custom Role replaces the report's own roles. General Ledger lost Accounts User, Accounts Manager and Auditor.

## Decision

`fake_company_brand` gets a generic engine, `fake_company_brand.role_matrix`. An app declares its matrix in a `role_matrix` hook (a JSON file or a dotted path). The tenant app holds the data only, as `role_matrix.json`. The engine applies all the matrices after every migrate, after an app with a matrix is installed, and on demand for a System Manager. A run is idempotent and is one transaction.

The data lists roles, role profiles, rights per DocType and role (short codes), groups of hidden fields with a level and their readers, report roles and settings values. The module docstring documents the format.

### Replace semantics, for the matrix roles only

- Matrix roles must be the client's own roles. The engine refuses Administrator, Guest, All, Desk User, System Manager and any role that a DocType grants as standard, because it owns, and deletes, every Custom DocPerm row of a matrix role.

- On each DocType the matrix manages, the standard rows are copied once (`setup_custom_perms`), as Role Permission Manager does.
- A matrix role gets exactly one row per DocType and level, with the matrix flags. Any other row of a matrix role, on any DocType, is deleted. A right taken out of the data leaves every site at the next migrate.
- Every other role (ERPNext's, HRMS's, another app's) is never deleted. For each standard row of a managed DocType, the matching custom row must exist, and the standard flags are OR-ed into it at each run.

### Hidden fields

- The engine writes permlevel Property Setters marked with its module, and deletes its own setters that the data no longer lists.
- It never puts a level on a Table field. On a parent DocType the `*currency` and `*valuation` helpers take read-only (computed) fields only. Amounts are hidden in the child tables, input fields such as rates included, because Frappe does not reset the child rows of a new document.
- A saved document is different. For a user who cannot write the level, Frappe resets the hidden fields of every child row before validate: an existing row gets its saved values back, and a new row gets the child DocType's defaults (a rate of 0). ERPNext only fetches empty values again, so it keeps the zeros. A row whose item or unit changed also keeps the old item's rate. The engine adds a guard, a `before_validate` handler driven by each group's `guard` data, for these users:
  - a new or re-keyed row (`row_keys`: item, unit, conversion factor, warehouse, batch) gets its hidden fields copied from the line it was made from (`copy_from`, such as the purchase order line), or emptied so that ERPNext fetches them again from the price list or the valuation;
  - `refetch_always` fields are emptied on every row (a stock count's valuation is fetched again at posting, so a count saved on day 10 and submitted on day 15 does not revalue the stock). The owner, who writes the level, can still revalue;
  - a submit is refused when a row lacks its `submit_requires` link (a purchase receipt line without its order line), because the user would book a price they cannot see;
  - only the price inputs (rate, price list rate, discounts, margin) are copied from the source line, and only from a submitted line of the document the row names; the other hidden fields are emptied and computed again. Row keys are compared after normalising (empty, None and 0 alike);
  - a row whose unit or conversion factor differs from its source line is refused (`same_as_source`): the copied rate would apply to another unit (10 cartons at 80 switched to 120 units would value 9,600 instead of 800);
  - a purchase receipt's header discount and tax rows must be those of the purchase orders its rows come from, and empty without an order (`source_lock`): otherwise a user who cannot see costs could add a valuation charge or a discount and change the stock value;
  - a stock count line with no stock history is refused (`require_existing`): openings are the owner's, otherwise the valuation falls back on any buying price;
  - the guard relies on ERPNext's same-rate checks (`maintain_same_rate`, `maintain_same_sales_rate`) set to Stop, with an override role (the owner for buying, the management for selling) so a real invoice price or a renegotiated sale can still be booked.
- For a child field, the engine finds every parent DocType (DocField and Custom Field) and gives the readers their level row on each parent where they can read level 0.
- Levels 5 and above are used. ERPNext uses 1 and 2 on some DocTypes, and "All" reads level 1 on Sales Invoice. The engine warns when a level it uses has standard rows.

### Reports and settings

- A report's Custom Role is its own roles plus the matrix roles listed. Duplicates are deleted.
- A setting is applied once, and only if the field is empty. A field the site does not have yet is retried at the next run.
- A single DocType that an app syncs as a fixture is rewritten at every migrate, and the fields its file does not carry come back empty. Such a DocType's values belong in the fixture file, complete; the engine only re-sets empty values as a fallback. Settings go through the document, so its validation runs.

### Install order

`after_app_install` runs before the installing app's fixtures are synced, and the engine commits in the middle of the install. A fresh site must be migrated after its apps are installed. `scripts/remote/deploy-on-server.sh` does this.

## The frozen-permissions risk and its mitigation

Custom DocPerm still freezes the managed DocTypes. The OR refresh brings new standard grants at each migrate. It does not bring:

- a right that ERPNext removes from a standard row;
- a standard row that ERPNext gives to a matrix role (the matrix owns those roles);
- changes to the rows that a site edits by hand in Role Permission Manager. The next migrate keeps the site's extra grants, puts the matrix roles back, and also restores a standard right that someone removed from a standard role on a managed DocType.

To keep this surface small:

- The matrix only lists DocTypes that its roles really use. DocTypes that a generic app guards with its own role stay out (for example trade_import's Dossier Importation: the owner's profile gets trade_import's "Responsable Import" role instead).
- Before an ERPNext minor upgrade, compare the standard DocPerm of the managed DocTypes. The engine's summary (in "Fake Company Brand Role Matrix State") lists what each run changed.

## Options we did not choose

- **Exported fixtures** (the first version). Problems 1 to 5 above.
- **Role Permission Manager by hand on each site.** It cannot be reviewed or tested, and it differs between sites.
- **Custom DocPerm fixtures with fixed names.** This solves problem 1 only.
- **`has_permission` hooks in code.** Fine for document rules, but they cannot hide fields, and ERPNext's list views and reports bypass them.

## Consequences

Good:

- A client's rights are one reviewed file. The rights of a second client are a second file.
- Upgrades bring ERPNext's new grants to the managed DocTypes.
- Tests run as real users and check that the documents the warehouse and the management save keep their taxes, discounts and valuation.

Bad:

- Changes that a site makes by hand on a managed DocType are put back at each migrate (matrix roles exactly, standard roles up to their standard rights). Change the data instead.
- Permlevels only guard fields. A whitelisted method that returns a cost (`get_item_details` returns valuation_rate, `get_stock_balance_for` returns a stock count line's valuation), a report or a number card that sums a hidden field still shows the cost to whoever may call it. Report roles, number card roles and the matrix rights must close those.
- Input fields on a parent (header discount, discount percentage) cannot be hidden.
- A document mapped for a form (`make_mapped_doc`, such as Create > Purchase Receipt from an order) reaches the browser with its hidden values. They are not removed, because the new document needs the order's rates; without them ERPNext would fetch list prices.
- The version history that a form loads (`getdoc` docinfo) carries the raw before and after values of tracked DocTypes; the browser only hides them on screen. Jinja print formats print what their template prints. Both need their own fix (follow-up).
- The guard only covers the row keys, links and fields that the data lists. Another way to change a row's meaning keeps its old hidden values.
- A document created in one call (REST API, Data Import) by a user who cannot write the level keeps the hidden child values it was sent with: Frappe does not reset child rows of a new document. The guard still empties the `refetch_always` fields (a stock entry's basic rate, a stock count's valuation) and applies its refusals.
