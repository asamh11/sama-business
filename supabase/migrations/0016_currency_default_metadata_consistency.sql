-- 0016: align the per-organization default currency flag with the authoritative organization setting.
-- This only repairs currency preference metadata; no ledger amount or currency is converted.
begin;

update public.organization_currencies oc
set is_default = (oc.currency_code = o.default_currency)
from public.organizations o
where o.id=oc.org_id and oc.enabled;

commit;
