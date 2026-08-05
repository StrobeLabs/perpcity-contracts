# I-15

'Name: Unbounded symbol length enables metadata gas griefing
*Criticality: Info
Category: Gas Griefing
Researcher: Helix

#### **Description**

PerpFactory creation and Perp.setSymbol accept an unbounded ERC-721 symbol. A permissionless creator can therefore deploy factory-created markets with very large stored symbols, and the owner can later replace the symbol with similarly unbounded data.

Impact: Optional metadata consumers that batch-read factory markets may incur linear gas/return-data costs or need to skip the market. The revised PoC creates five distinct markets with 120KB symbols and measures more than 400K gas per read and 2M gas for the batch. The attacker bears the write cost, consumers can isolate or cap calls, and no trading, liquidation, solvency, or accounting path reads symbol, so this is informational hardening rather than protocol DoS.

#### **Recommendation**

Cap symbol length at creation and in setSymbol; consider analogous limits for name and tokenURI. Document that factory-created status does not imply safe metadata, and have integrations identify markets by address and beacon while isolating metadata responses.