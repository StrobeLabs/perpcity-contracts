# M-01

'Name: Deploy Script Still Uses Mock Contracts
*Criticality: Medium
Category: Warning
Client Status: Pending
Guardian Status: Pending
Location: https://github.com/GuardianOrg/perpcity-contracts-team1-1779718822807/blob/68093f9c48dc05dc917ed94cc458f06893579a6f/script/Deploy.s.sol#L11-L15
Researcher: Cosine (U08CQATQK7A)
Submitted date: July 20, 2026 1:48 PM (GMT+2)
Thread ID: https://app.slack.com/client/TXXXXXX/C0B60KS497C

**Description**
The deploy script still uses the mock contracts instead of the real implementations that are now implemented in the codebase.

**Recommendation**
Update the deploy script.