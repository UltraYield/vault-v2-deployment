set shell := ["bash", "-eu", "-o", "pipefail", "-c"]

script := "script/DeployVaultV2WithMarketAdapter.s.sol:DeployVaultV2WithMarketAdapter"

# Simulate script execution (no on-chain broadcast).
vault-simulate *args:
    forge script {{script}} -vvv --rpc-url https://rpc.mainnet.citrea.xyz {{args}}

# Deploy on-chain and verify contracts.
vault-deploy *args:
    forge script {{script}} -vvv --broadcast --verify --slow --rpc-url https://rpc.mainnet.citrea.xyz {{args}}
