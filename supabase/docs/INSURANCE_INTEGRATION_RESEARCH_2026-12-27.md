# Insurance integration: future commercial pilot (2026-12-27)

**Decision:** Research only; defer implementation until iVisit has traffic and a contracted hospital/HMO pilot. iVisit coordinates care and billing; the insurer/HMO retains coverage, authorization, adjudication and remittance authority. No underwriting or new financial risk on iVisit's balance sheet. Do not gate emergency dispatch on insurance clearance.

## Existing model and gap
- Finance pillar has `insurance_policies` (patient-entered plan/card metadata, limits, dates, verified flag) and `insurance_billing` (request, hospital, patient, policy, amounts, claim reference and pending/approved/paid/rejected states).
- Ops pillar `validate_insurance_coverage` evaluates local active/amount data, not payer eligibility, expiry, provider network or covered service. `process_insurance_claim` calculates and records a pending bill locally; it does not submit a claim to an insurer. Existing patient insurance service owns metadata/card handling. Do not treat local amounts as verified benefits or call them claim approval.
- Keep patient insurance data least-privilege; verified-insurance privacy gate remains in force. No new tables or functions at this research stage.

## Phases and evidence
1. Manual pilot: contracted hospital uses HMO portal for eligibility, preauthorization, claim and remittance; capture payer reference, timestamp, scope and decision separately. No payment settlement without remittance evidence. Estimate 1–2 engineering weeks after partner access; exclude commercial/legal lead time.
2. One payer/aggregator API: server-side facility-scoped credentials, minimal patient data, distinct eligibility/preauthorization/claim/remittance state, verified signed webhook, idempotency, retries, status queries, reconciliation, audit, consent and role permissions. Estimate 3–6 weeks once sandbox/agreements exist; not a commitment.
3. Broader payer coverage/automated adjudication: only after real volume, contracting, tariffs/coding, actual payer network and reconciliation evidence; several months depending on partners.

## Nigerian primary sources / candidates
- NHIA accredited HMO and provider directories: https://www.nhia.gov.ng/hmo/ and https://www.nhia.gov.ng/hcps/ ; claims guidance: https://www.nhia.gov.ng/download/standard-operating-procedure-for-claims-submission-review-and-payment/ . NHIA Act: https://www.nhia.gov.ng/wp-content/uploads/2024/03/NHIA-Act-2022-Gazetted-Copy.pdf . Confirm licensing/accreditation and commercial agreements with counsel before launch.
- Reliance HMO manual portal/preauthorization: https://getreliancehealth.com/nigeria/hmo-pre-authorisation-codes/ .
- Pierflow provider API documents eligibility, preauthorization, claims and remittance with signed webhooks: https://www.pierflow.com/docs/care ; claims capabilities and limits: https://www.pierflow.com/docs/claims . HXC alternative: https://www.hxc.ng/provide/hospitals and https://www.hxc.ng/provider-agreement . Neither vendor commercial readiness, actual network, price nor access has been confirmed; no contact made.
- Nigerian Data Protection Act: https://ndpc.gov.ng/wp-content/uploads/2024/03/Nigeria_Data_Protection_Act_2023.pdf ; assess lawful basis, health-data safeguards, processor agreements and DPIA before transmitting records. Emergency care must proceed without insurer clearance: https://health.gov.ng/faqs/ .
- Emergency ambulance partnership avenue (not assumed covered): https://www.nhia.gov.ng/basic-health-care-provision-fund/ .
