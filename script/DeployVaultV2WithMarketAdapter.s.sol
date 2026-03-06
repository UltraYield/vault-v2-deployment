// SPDX-License-Identifier: GPL-2.0-or-later
pragma solidity 0.8.28;

import {Script, console} from "forge-std/Script.sol";
import {IVaultV2} from "vault-v2/interfaces/IVaultV2.sol";
import {VaultV2} from "vault-v2/VaultV2.sol";
import {VaultV2Factory} from "vault-v2/VaultV2Factory.sol";
import {IMorphoMarketV1AdapterV2} from "vault-v2/adapters/interfaces/IMorphoMarketV1AdapterV2.sol";
import {IMorphoMarketV1AdapterV2Factory} from "vault-v2/adapters/interfaces/IMorphoMarketV1AdapterV2Factory.sol";
import {IERC20} from "openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";
import {IERC20Metadata} from "openzeppelin-contracts/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {IMorpho, MarketParams, Id, Position} from "morpho-blue/src/interfaces/IMorpho.sol";

/// @title DeployVaultV2WithMarketAdapter
/// @notice Deployment script for VaultV2 with MorphoMarketV1AdapterV2 (direct Morpho Blue market access)
/// @dev This script deploys a VaultV2 that connects directly to Morpho Blue markets,
///      bypassing MetaMorpho (Vault V1). Use this when you want direct market access.
///
///      Key differences from DeployVaultV2.s.sol (which uses MorphoVaultV1Adapter):
///      - No Vault V1 (MetaMorpho) required
///      - Direct access to Morpho Blue markets
///      - 3-level cap structure: adapter → collateral token → market params
///      - Adapter has its own independent timelock system
///      - Markets must have dead deposits (1e9 or 1e12 shares to 0xDEAD) before use
///
///      The script configures one initial market end-to-end (liquidity adapter + caps + dead deposit checks).
///      After deployment, configure additional markets/caps as needed.
///      See docs/build_own_script.md for market configuration details.
///
///      ============================================================================
///      MORPHO LISTING REQUIREMENT: Naming Restriction
///      ============================================================================
///      The vault's name and symbol CANNOT contain the word "morpho" (case insensitive).
///
///      This is validated during the listing process, not by this script.
///      When creating your vault, ensure you choose a name/symbol that does NOT include:
///      - "morpho", "Morpho", "MORPHO", etc.
///
///      Example valid names: "My USDC Vault", "Blue Chip Yield"
///      Example invalid names: "Morpho USDC Vault", "My MorphoVault"
///      ============================================================================
///
///      ============================================================================
///      DEPLOYMENT PHASES OVERVIEW
///      ============================================================================
///      Phase 1:  Deploy VaultV2 instance via factory
///      Phase 2:  Set vault name and symbol
///      Phase 3:  Configure temporary permissions for deployment
///      Phase 4:  Deploy MorphoMarketV1AdapterV2 via factory
///      Phase 5:  Submit timelocked configuration changes
///      Phase 6:  Execute immediate configuration changes + abdications
///      Phase 7:  Configure market and liquidity adapter
///      Phase 8:  Execute vault dead deposit (inflation attack protection)
///      Phase 9:  Configure fee recipients and fee rates
///      Phase 10: Configure VaultV2 timelocks
///      Phase 11: Configure adapter timelocks
///      Phase 12: Set final role assignments (owner, curator, sentinel)
///      Phase 13: Validate final deployment state
///      ============================================================================
contract DeployVaultV2WithMarketAdapter is Script {
    uint256 constant DEAD_DEPOSIT_HIGH_DECIMALS = 1e9; // For assets with >= 10 decimals
    uint256 constant DEAD_DEPOSIT_LOW_DECIMALS = 1e12; // For assets with <= 9 decimals
    uint8 constant DECIMALS_THRESHOLD = 10;
    uint256 constant DEAD_DEPOSIT_AMOUNT = 1e6; // 1 unit for asset with 6 decimals
    uint256 constant WAD = 1e18; // 1 unit given 18 decimals
    uint128 constant MAX_UINT128 = type(uint128).max;
    address constant DEAD_ADDRESS = address(0xDEAD);

    /// @notice Configuration struct for deployment parameters
    /// @dev Each field serves a specific purpose in the deployment:
    ///
    ///      ROLE ADDRESSES:
    ///      - owner: Final owner after deployment, has full administrative control
    ///      - curator: Can manage vault parameters (caps, markets, etc.)
    ///      - allocator: Address expected to hold allocator permissions at the end
    ///      - sentinel: Optional emergency role for protective actions
    ///
    ///      INFRASTRUCTURE:
    ///      - loanToken: Vault asset (underlying ERC20 accepted by the vault)
    ///      - collateralToken: Expected collateral token of the initial Morpho market
    ///      - adapterRegistry: Morpho's registry that validates adapters
    ///      - vaultV2FactoryAddress: Factory contract for creating VaultV2 instances
    ///      - morphoMarketAdapterFactoryAddress: Factory for MorphoMarketV1AdapterV2
    ///
    ///      FIRST MARKET:
    ///      - marketId: Morpho Blue market ID
    ///      - collateralTokenCap: Maximum allocation to this collateral token
    ///      - marketCap: Maximum allocation to this specific market
    ///
    ///      FEES:
    ///      - performanceFee: Vault performance fee value
    ///      - managementFee: Vault management fee value
    ///      - feeRecipient: Recipient for both performance and management fees
    ///
    ///      TIMELOCKS:
    ///      - Vault and adapter timelocks are configured in this script
    struct Config {
        string name;
        string symbol;
        address owner;
        address curator;
        address allocator;
        address sentinel;
        address loanToken;
        address collateralToken;
        address adapterRegistry;
        address vaultV2FactoryAddress;
        address morphoMarketAdapterFactoryAddress;
        bytes32 marketId;
        uint128 collateralTokenCap;
        uint128 marketCap;
        uint256 performanceFee;
        uint256 managementFee;
        address feeRecipient;
    }

    struct VaultTimelocks {
        uint256 addAdapter;
        uint256 increaseAbsoluteCap;
        uint256 increaseRelativeCap;
        uint256 setForceDeallocatePenalty;
        uint256 abdicate;
        uint256 removeAdapter;
        uint256 increaseTimelock;
    }

    struct AdapterTimelocks {
        uint256 abdicate;
        uint256 setSkimRecipient;
        uint256 burnShares;
        uint256 increaseTimelock;
    }

    /// @notice Main deployment function that reads configuration from environment variables
    /// @return vaultV2Address The address of the deployed VaultV2 instance
    function run() external returns (address) {
        Config memory config = readEnvironmentConfig();
        return deployVaultV2WithConfig(config);
    }

    /// @notice Deploy VaultV2 with explicit configuration parameters
    /// @param name The name of the vault
    /// @param symbol The symbol of the vault
    /// @param owner Address that will own the vault after deployment
    /// @param curator Address that can manage vault parameters
    /// @param allocator Address that can allocate funds to adapters
    /// @param sentinel Address that can perform emergency actions (optional)
    /// @param loanToken The underlying loan token address
    /// @param collateralToken The underlying collateral token address
    /// @param adapterRegistry Address of the adapter registry
    /// @param vaultV2FactoryAddress Address of the VaultV2 factory
    /// @param morphoMarketAdapterFactoryAddress Address of the MorphoMarketV1AdapterV2 factory
    /// @param marketId Morpho Blue market ID for first market
    /// @param collateralTokenCap Absolute cap for collateral token level
    /// @param marketCap Absolute cap for market level
    /// @param performanceFee The performance fee
    /// @param managementFee The management fee
    /// @param feeRecipient The fee recipient
    /// @return vaultV2Address The address of the deployed VaultV2 instance
    function runWithArguments(
        string memory name,
        string memory symbol,
        address owner,
        address curator,
        address allocator,
        address sentinel,
        address loanToken,
        address collateralToken,
        address adapterRegistry,
        address vaultV2FactoryAddress,
        address morphoMarketAdapterFactoryAddress,
        bytes32 marketId,
        uint128 collateralTokenCap,
        uint128 marketCap,
        uint256 performanceFee,
        uint256 managementFee,
        address feeRecipient
    ) public returns (address) {
        Config memory config = Config({
            name: name,
            symbol: symbol,
            owner: owner,
            curator: curator,
            allocator: allocator,
            sentinel: sentinel,
            loanToken: loanToken,
            collateralToken: collateralToken,
            adapterRegistry: adapterRegistry,
            vaultV2FactoryAddress: vaultV2FactoryAddress,
            morphoMarketAdapterFactoryAddress: morphoMarketAdapterFactoryAddress,
            marketId: marketId,
            collateralTokenCap: collateralTokenCap,
            marketCap: marketCap,
            performanceFee: performanceFee,
            managementFee: managementFee,
            feeRecipient: feeRecipient
        });

        return deployVaultV2WithConfig(config);
    }

    /// @notice Read configuration from environment variables
    /// @return config Deployment configuration struct
    /// @dev Environment variables:
    ///      Required:
    ///      NAME, SYMBOL, DEPLOYER, OWNER, LOAN_TOKEN, COLLATERAL_TOKEN,
    ///      ADAPTER_REGISTRY, VAULT_V2_FACTORY, MORPHO_MARKET_V1_ADAPTER_V2_FACTORY,
    ///      MARKET_ID, COLLATERAL_TOKEN_CAP, MARKET_CAP,
    ///      PERFORMANCE_FEE, MANAGEMENT_FEE, FEE_RECIPIENT
    ///      Optional: CURATOR, ALLOCATOR, SENTINEL (defaults to OWNER or address(0))
    function readEnvironmentConfig() internal view returns (Config memory config) {
        config.name = vm.envString("NAME");
        config.symbol = vm.envString("SYMBOL");
        config.owner = vm.envAddress("OWNER");
        config.curator = vm.envOr("CURATOR", config.owner);
        config.allocator = vm.envOr("ALLOCATOR", config.owner);
        config.sentinel = vm.envOr("SENTINEL", address(0));
        config.loanToken = vm.envAddress("LOAN_TOKEN");
        config.collateralToken = vm.envAddress("COLLATERAL_TOKEN");
        config.adapterRegistry = vm.envAddress("ADAPTER_REGISTRY");
        config.vaultV2FactoryAddress = vm.envAddress("VAULT_V2_FACTORY");
        config.morphoMarketAdapterFactoryAddress = vm.envAddress("MORPHO_MARKET_V1_ADAPTER_V2_FACTORY");
        // First market configuration
        config.marketId = vm.envBytes32("MARKET_ID");
        config.collateralTokenCap = uint128(vm.envUint("COLLATERAL_TOKEN_CAP"));
        config.marketCap = uint128(vm.envUint("MARKET_CAP"));
        config.performanceFee = vm.envUint("PERFORMANCE_FEE");
        config.managementFee = vm.envUint("MANAGEMENT_FEE");
        config.feeRecipient = vm.envAddress("FEE_RECIPIENT");
    }

    function validateConfig(Config memory config) internal pure {
        require(bytes(config.name).length > 0, "NAME is required");
        require(bytes(config.symbol).length > 0, "SYMBOL is required");
        require(config.owner != address(0), "OWNER is required");
        require(config.curator != address(0), "CURATOR is required");
        require(config.allocator != address(0), "ALLOCATOR is required");
        require(config.loanToken != address(0), "LOAN_TOKEN is required");
        require(config.collateralToken != address(0), "COLLATERAL_TOKEN is required");
        require(config.adapterRegistry != address(0), "ADAPTER_REGISTRY is required");
        require(config.vaultV2FactoryAddress != address(0), "VAULT_V2_FACTORY is required");
        require(config.morphoMarketAdapterFactoryAddress != address(0), "MORPHO_MARKET_V1_ADAPTER_V2_FACTORY is required");
        require(config.marketId != bytes32(0), "MARKET_ID is required");
        require(config.collateralTokenCap > 0, "COLLATERAL_TOKEN_CAP is required");
        require(config.marketCap > 0, "MARKET_CAP is required");
        require(config.feeRecipient != address(0), "FEE_RECIPIENT is required");
    }

    /// @notice Main deployment logic with comprehensive vault setup
    function deployVaultV2WithConfig(Config memory config) internal returns (address) {
        console.log("Deploying VaultV2...");
        address deployer = resolveDeployer();
        console.log("Deployer:", deployer);
        validateConfig(config);

        vm.startBroadcast();

        console.log("1. Deploy VaultV2 instance");
        VaultV2 deployedVaultV2 =
            deployVaultV2Instance(config.vaultV2FactoryAddress, deployer, config.loanToken, config.name, config.symbol);

        console.log("2. Set name and symbol");
        setNameAndSymbol(deployedVaultV2, config.name, config.symbol);

        console.log("3. Configure temporary permissions");
        configureTemporaryPermissions(deployedVaultV2, deployer);

        console.log("4. Deploy and configure MorphoMarketV1AdapterV2");
        IMorphoMarketV1AdapterV2 adapter =
            deployAndConfigureMorphoMarketAdapter(config.morphoMarketAdapterFactoryAddress, address(deployedVaultV2));

        console.log("5. Submit timelocked configuration changes");
        submitTimelockedConfigurationChanges(
            deployedVaultV2,
            deployer,
            config.allocator,
            config.adapterRegistry,
            address(adapter)
        );

        console.log("6. Execute immediate configuration changes timelocked earlier");
        executeImmediateConfigurationChanges(
            deployedVaultV2,
            deployer,
            config.adapterRegistry,
            address(adapter)
        );

        // MORPHO LISTING REQUIREMENT: No Idle Liquidity
        // ============================================================================
        // The listing requirement states: "Vault asset balance must be zero"
        //
        // This means ALL deposited funds must be allocated to markets, not sitting
        // idle in the vault contract. The liquidityAdapter automatically allocates
        // incoming deposits to the configured market.
        //
        // WITH a market configured:
        //   - liquidityAdapter is set with encoded MarketParams
        //   - Deposits automatically allocate to the market
        //   - Vault satisfies the "No Idle Liquidity" requirement
        // ============================================================================
        //
        // IMPORTANT: This must happen BEFORE the dead deposit because:
        // - MorphoMarketV1AdapterV2 requires encoded MarketParams in liquidityData
        // - If liquidityAdapter is set with empty data, allocate() will revert on abi.decode
        // - Without a market, we leave liquidityAdapter unset so deposits stay idle in vault
        console.log("7. Configure market and liquidity adapter");
        configureMarketAndLiquidityAdapter(deployedVaultV2, adapter, config);

        console.log("8. Execute dead deposit");
        executeDeadDeposit(deployedVaultV2, adapter, config);

        console.log("9. Set the fees for the vault");
        setFees(deployedVaultV2, config.performanceFee, config.managementFee, config.feeRecipient);

        console.log("10. Configure vault timelocks");
        configureVaultTimelocks(deployedVaultV2);

        console.log("11. Configure adapter timelocks");
        configureAdapterTimelocks(adapter);

        console.log("12. Set final role assignments");
        setFinalRoleAssignments(deployedVaultV2, config.owner, config.curator, config.allocator, config.sentinel);

        vm.stopBroadcast();

        console.log("13. Validate final state");
        validateFinalState(deployedVaultV2, adapter, config);

        console.log("");
        console.log("======== DEPLOYMENT COMPLETE ========");
        console.log("VaultV2:", address(deployedVaultV2));
        console.log("MorphoMarketV1AdapterV2:", address(adapter));

        return address(deployedVaultV2);
    }

    //////////////////
    /// Deployment ///
    //////////////////

    /// @notice Deploy the VaultV2 instance using the factory
    function deployVaultV2Instance(address factoryAddress, address temporaryOwner, address underlyingAsset, string memory name, string memory symbol)
        internal
        returns (VaultV2)
    {
        bytes32 salt = keccak256(abi.encodePacked(name, symbol));
        VaultV2Factory factory = VaultV2Factory(factoryAddress);
        address vaultAddress = factory.createVaultV2(temporaryOwner, underlyingAsset, salt);

        console.log("- VaultV2 deployed at:", vaultAddress);
        return VaultV2(vaultAddress);
    }

    /// @notice Deploy and verify the MorphoMarketV1AdapterV2
    function deployAndConfigureMorphoMarketAdapter(address factoryAddress, address vaultV2Address)
        internal
        returns (IMorphoMarketV1AdapterV2)
    {
        IMorphoMarketV1AdapterV2Factory factory = IMorphoMarketV1AdapterV2Factory(factoryAddress);
        address adapterAddress = factory.createMorphoMarketV1AdapterV2(vaultV2Address);

        // Verify factory registration
        require(factory.isMorphoMarketV1AdapterV2(adapterAddress), "Adapter not registered in factory");

        // Verify adapter configuration
        IMorphoMarketV1AdapterV2 adapter = IMorphoMarketV1AdapterV2(adapterAddress);
        require(adapter.parentVault() == vaultV2Address, "Parent vault mismatch");

        console.log("- MorphoMarketV1AdapterV2 deployed at:", adapterAddress);
        console.log("- Morpho:", adapter.morpho());
        console.log("- Adaptive Curve IRM:", adapter.adaptiveCurveIrm());

        return adapter;
    }

    /////////////////////
    /// Configuration ///
    /////////////////////

    /// @notice Set the name and symbol for the vault
    function setNameAndSymbol(VaultV2 vault, string memory name, string memory symbol) internal {
        vault.setName(name);
        vault.setSymbol(symbol);
        console.log("- Name and symbol set:");
        console.log("- name:", vault.name());
        console.log("- symbol:", vault.symbol());
    }

    /// @notice Configure temporary permissions for deployment process
    function configureTemporaryPermissions(VaultV2 vault, address temporaryCurator) internal {
        vault.setCurator(temporaryCurator);
        console.log("- Temporary curator assigned:", temporaryCurator);
    }

    /// @notice Submit configuration actions while timelocks are still zero
    /// @dev Every state-changing call executed later in this script is submitted first so the
    ///      queued operation is present before the corresponding direct call.
    function submitTimelockedConfigurationChanges(
        VaultV2 vault,
        address temporaryAllocator,
        address finalAllocator,
        address registry,
        address adapter
    ) internal {
        // Submit allocator role changes
        vault.submit(abi.encodeCall(vault.setIsAllocator, (temporaryAllocator, true)));
        if (temporaryAllocator != finalAllocator) {
            vault.submit(abi.encodeCall(vault.setIsAllocator, (temporaryAllocator, false)));
            vault.submit(abi.encodeCall(vault.setIsAllocator, (finalAllocator, true)));
        }

        // Submit adapter registry configuration
        vault.submit(abi.encodeCall(vault.setAdapterRegistry, (registry)));

        // NOTE: liquidityAdapterAndData is NOT set here - it requires encoded MarketParams
        // It will be set in configureMarketAndLiquidityAdapter when a market is specified

        // Submit adapter and cap configurations
        bytes memory adapterIdData = abi.encode("this", adapter);
        vault.submit(abi.encodeCall(vault.addAdapter, (adapter)));
        vault.submit(abi.encodeCall(vault.increaseAbsoluteCap, (adapterIdData, MAX_UINT128)));
        vault.submit(abi.encodeCall(vault.increaseRelativeCap, (adapterIdData, WAD)));

        // Submit abdication for setAdapterRegistry
        vault.submit(abi.encodeCall(vault.abdicate, (IVaultV2.setAdapterRegistry.selector)));

        // Submit abdication for critical gates (preserves non-custodial properties)
        vault.submit(abi.encodeCall(vault.abdicate, (IVaultV2.setReceiveSharesGate.selector)));
        vault.submit(abi.encodeCall(vault.abdicate, (IVaultV2.setSendSharesGate.selector)));
        vault.submit(abi.encodeCall(vault.abdicate, (IVaultV2.setReceiveAssetsGate.selector)));        
        console.log("- Timelocked configuration changes submitted successfully");
    }

    /// @notice Execute initial configuration immediately (while timelock == 0)
    /// @dev This applies adapter registry, allocator, adapter caps, and required abdications.
    function executeImmediateConfigurationChanges(
        VaultV2 vault,
        address temporaryAllocator,
        address registry,
        address adapter
    ) internal {
        // Execute adapter registry configuration
        vault.setAdapterRegistry(registry);

        // Execute allocator role configuration
        vault.setIsAllocator(temporaryAllocator, true);

        // Execute adapter configuration
        vault.addAdapter(adapter);

        // NOTE: liquidityAdapterAndData is NOT set here - it requires encoded MarketParams
        // It will be set in configureMarketAndLiquidityAdapter when a market is specified

        // Execute adapter-level cap configurations
        bytes memory adapterIdData = abi.encode("this", adapter);
        vault.increaseAbsoluteCap(adapterIdData, MAX_UINT128);
        vault.increaseRelativeCap(adapterIdData, WAD);

        // Verify adapterRegistry is set before abdication
        require(vault.adapterRegistry() == registry, "adapterRegistry must be set to registry before abdication");
        
        // Execute abdication for setAdapterRegistry
        vault.abdicate(IVaultV2.setAdapterRegistry.selector);

        // Verify gates are set to address(0) before abdication
        require(vault.receiveSharesGate() == address(0), "receiveSharesGate must be address(0) before abdication");
        require(vault.sendSharesGate() == address(0), "sendSharesGate must be address(0) before abdication");
        require(vault.receiveAssetsGate() == address(0), "receiveAssetsGate must be address(0) before abdication");

        // Execute abdication for critical gates (preserves non-custodial properties)
        vault.abdicate(IVaultV2.setReceiveSharesGate.selector);
        vault.abdicate(IVaultV2.setSendSharesGate.selector);
        vault.abdicate(IVaultV2.setReceiveAssetsGate.selector);

        // Verify all abdications were successful
        require(vault.abdicated(IVaultV2.setAdapterRegistry.selector), "setAdapterRegistry abdication failed");
        require(vault.abdicated(IVaultV2.setReceiveSharesGate.selector), "setReceiveSharesGate abdication failed");
        require(vault.abdicated(IVaultV2.setSendSharesGate.selector), "setSendSharesGate abdication failed");
        require(vault.abdicated(IVaultV2.setReceiveAssetsGate.selector), "setReceiveAssetsGate abdication failed");

        console.log("- Immediate configuration changes executed successfully:");
        console.log("- Adapter registry set and abdicated");
        console.log("- Adapter-level caps configured (unlimited)");
        console.log("- Critical gates abdicated (non-custodial properties preserved)");
    }

    /// @notice Set final role assignments for the vault
    function setFinalRoleAssignments(VaultV2 vault, address owner, address curator, address allocator, address sentinel)
        internal
    {
        address deployer = resolveDeployer();
        if (deployer != allocator) {
            vault.setIsAllocator(deployer, false);
            console.log("- Allocator role renounced by deployer");
            vault.setIsAllocator(allocator, true);
            console.log("- Allocator role granted to", allocator);
        }
        if (sentinel != address(0)) {
            vault.setIsSentinel(sentinel, true);
            console.log("- Sentinel role granted to", sentinel);
        }
        vault.setCurator(curator);
        console.log("- Curator role granted to", curator);
        vault.setOwner(owner);
        console.log("- Owner role granted to", owner);

        console.log("- Final role assignments completed");
    }

    /// @notice Get the required dead deposit amount based on asset decimals
    /// @dev Returns hardcoded value of 1e6 and ensures that asset decimals value is equal to 6
    function getDeadDepositAmount(address asset) internal view returns (uint256) {
        require(IERC20Metadata(asset).decimals() == 6, "Script assumes asset decimals is 6");
        return DEAD_DEPOSIT_AMOUNT;
    }

    /// @notice Get the required dead deposit shares based on asset decimals
    /// @dev Returns 1e9 for assets with >= 10 decimals, 1e12 for assets with <= 9 decimals
    function getMinDeadShares(address asset) internal view returns (uint256) {
        uint8 decimals = IERC20Metadata(asset).decimals();
        return decimals >= DECIMALS_THRESHOLD ? DEAD_DEPOSIT_HIGH_DECIMALS : DEAD_DEPOSIT_LOW_DECIMALS;
    }

    /// @notice Execute dead deposit to seed the vault with initial liquidity
    /// @dev Mints shares to 0xDEAD for inflation attack protection. The required share amount
    ///      depends on loan token decimals and is verified against market dead supply shares.
    function executeDeadDeposit(VaultV2 vault, IMorphoMarketV1AdapterV2 adapter, Config memory config) internal {
        IERC20 asset = IERC20(config.loanToken);
        uint256 amount = getDeadDepositAmount(address(asset));
        console.log("- Dead deposit amount:", amount);

        // Check deployer's balance
        address depositor = resolveDeployer();
        uint256 balance = asset.balanceOf(depositor);
        require(balance >= amount, "Insufficient token balance for dead deposit");

        asset.approve(address(vault), amount);
        uint256 sharesMinted = vault.deposit(amount, DEAD_ADDRESS);
        uint256 sharesBalance = vault.balanceOf(DEAD_ADDRESS);
        uint256 deadSupplyShares = adapter.supplyShares(config.marketId);
        console.log("- Vault dead deposit executed:", amount, "wei to 0xDEAD");
        console.log("- Shares minted:", sharesMinted);
        console.log("- Shares balance:", sharesBalance);
        console.log("- Dead supply shares:", deadSupplyShares);

        // Check if market has sufficient dead deposit
        uint256 minDeadShares = getMinDeadShares(address(asset));
        require(deadSupplyShares >= minDeadShares, "Market does not have sufficient dead deposit");
    }

    /// @notice Configure the first market with liquidity adapter setup and cap configuration
    /// @dev This function:
    ///      1. Looks up MarketParams from Morpho using idToMarketParams
    ///      2. Validates market params (loanToken matches asset, irm matches adaptiveCurveIrm)
    ///      3. Sets liquidityAdapterAndData with encoded MarketParams (required for allocate)
    ///      4. Configures collateral token cap (absolute + 100% relative)
    ///      5. Configures market cap (absolute + 100% relative)
    ///
    ///      IMPORTANT: liquidityAdapterAndData must be set with encoded MarketParams because
    ///      MorphoMarketV1AdapterV2.allocate() does: `abi.decode(data, (MarketParams))`
    ///      Setting it with empty data causes allocate to revert.
    function configureMarketAndLiquidityAdapter(
        VaultV2 vault,
        IMorphoMarketV1AdapterV2 adapter,
        Config memory config
    ) internal {
        address morpho = adapter.morpho();

        // Look up MarketParams from Morpho
        MarketParams memory marketParams = IMorpho(morpho).idToMarketParams(Id.wrap(config.marketId));

        // Validate market params
        validateMarketParams(marketParams, config.loanToken, config.collateralToken, adapter.adaptiveCurveIrm());

        console.log("- Configuring market and liquidity adapter");
        console.log("- Market ID:       ", vm.toString(config.marketId));
        console.log("- Loan Token:      ", marketParams.loanToken);
        console.log("- Collateral Token:", marketParams.collateralToken);
        console.log("- IRM:             ", marketParams.irm);
        console.log("- Oracle:          ", marketParams.oracle);
        console.log("- LLTV:            ", marketParams.lltv);

        // Set liquidityAdapterAndData with encoded MarketParams.
        // MorphoMarketV1AdapterV2.allocate() decodes liquidityData as MarketParams.
        bytes memory liquidityData = abi.encode(marketParams);
        vault.submit(abi.encodeCall(vault.setLiquidityAdapterAndData, (address(adapter), liquidityData)));
        vault.setLiquidityAdapterAndData(address(adapter), liquidityData);

        console.log("- Liquidity adapter set with encoded MarketParams");

        // Configure collateral token caps (absolute + 100% relative)
        bytes memory collateralTokenIdData = abi.encode("collateralToken", marketParams.collateralToken);
        vault.submit(abi.encodeCall(vault.increaseAbsoluteCap, (collateralTokenIdData, config.collateralTokenCap)));
        vault.submit(abi.encodeCall(vault.increaseRelativeCap, (collateralTokenIdData, WAD)));
        vault.increaseAbsoluteCap(collateralTokenIdData, config.collateralTokenCap);
        vault.increaseRelativeCap(collateralTokenIdData, WAD);

        console.log("- Collateral token cap set:", config.collateralTokenCap, "(absolute), 100% (relative)");

        // Configure market caps (absolute + 100% relative)
        bytes memory marketIdData = abi.encode("this/marketParams", address(adapter), marketParams);
        vault.submit(abi.encodeCall(vault.increaseAbsoluteCap, (marketIdData, config.marketCap)));
        vault.submit(abi.encodeCall(vault.increaseRelativeCap, (marketIdData, WAD)));
        vault.increaseAbsoluteCap(marketIdData, config.marketCap);
        vault.increaseRelativeCap(marketIdData, WAD);

        console.log("- Market cap set:", config.marketCap, "(absolute), 100% (relative)");
    }

    /// @notice Set the fees for the vault
    function setFees(VaultV2 vault, uint256 performanceFee, uint256 managementFee, address feeRecipient) internal {
        require(feeRecipient != address(0), "feeRecipient cannot be zero");

        vault.submit(abi.encodeCall(vault.setPerformanceFeeRecipient, (feeRecipient)));
        vault.submit(abi.encodeCall(vault.setManagementFeeRecipient, (feeRecipient)));
        vault.submit(abi.encodeCall(vault.setPerformanceFee, (performanceFee)));
        vault.submit(abi.encodeCall(vault.setManagementFee, (managementFee)));

        vault.setPerformanceFeeRecipient(feeRecipient);
        vault.setManagementFeeRecipient(feeRecipient);
        vault.setPerformanceFee(performanceFee);
        vault.setManagementFee(managementFee);

        console.log("- Fees set");
        console.log("- Performance Fee:", vault.performanceFee());
        console.log("- Management Fee:", vault.managementFee());
        console.log("- Performance Fee Recipient:", vault.performanceFeeRecipient());
        console.log("- Management Fee Recipient:", vault.managementFeeRecipient());
    }

    function getVaultTimelocks() internal pure returns (VaultTimelocks memory) {
        return VaultTimelocks({
            // 3-day minimum functions
            addAdapter: 3 days,
            increaseAbsoluteCap: 3 days,
            increaseRelativeCap: 3 days,
            setForceDeallocatePenalty: 3 days,
            // 7-day minimum functions
            abdicate: 7 days,
            removeAdapter: 7 days,
            increaseTimelock: 7 days
        });
    }

    function getAdapterTimelocks() internal pure returns (AdapterTimelocks memory) {
        return AdapterTimelocks({
            abdicate: 3 days,
            setSkimRecipient: 3 days,
            burnShares: 3 days,
            increaseTimelock: 3 days
        });
    }

    /// @notice Configure timelocks for VaultV2 functions
    /// @dev MORPHO LISTING REQUIREMENT: Timelocks must be 3-7 days depending on function
    ///      - 7 days minimum: increaseTimelock, removeAdapter, abdicate
    ///      - 3 days minimum: addAdapter, increaseRelativeCap, setForceDeallocatePenalty, increaseAbsoluteCap
    ///
    ///      IMPORTANT: increaseTimelock.selector must be configured LAST because once timelocked,
    ///      subsequent calls require waiting for the timelock to expire.
    function configureVaultTimelocks(IVaultV2 vault) internal {
        VaultTimelocks memory timelocks = getVaultTimelocks();
        // addAdapter
        increaseVaultTimelock(vault, IVaultV2.addAdapter.selector, timelocks.addAdapter);
        console.log("- Did set 'addAdapter' timelock to", timelocks.addAdapter, "seconds");
        // increaseAbsoluteCap
        increaseVaultTimelock(vault, IVaultV2.increaseAbsoluteCap.selector, timelocks.increaseAbsoluteCap);
        console.log("- Did set 'increaseAbsoluteCap' timelock to", timelocks.increaseAbsoluteCap, "seconds");
        // increaseRelativeCap
        increaseVaultTimelock(vault, IVaultV2.increaseRelativeCap.selector, timelocks.increaseRelativeCap);
        console.log("- Did set 'increaseRelativeCap' timelock to", timelocks.increaseRelativeCap, "seconds");
        // setForceDeallocatePenalty
        increaseVaultTimelock(vault, IVaultV2.setForceDeallocatePenalty.selector, timelocks.setForceDeallocatePenalty);
        console.log("- Did set 'setForceDeallocatePenalty' timelock to", timelocks.setForceDeallocatePenalty, "seconds");
        // abdicate
        increaseVaultTimelock(vault, IVaultV2.abdicate.selector, timelocks.abdicate);
        console.log("- Did set 'abdicate' timelock to", timelocks.abdicate, "seconds");
        // removeAdapter
        increaseVaultTimelock(vault, IVaultV2.removeAdapter.selector, timelocks.removeAdapter);
        console.log("- Did set 'removeAdapter' timelock to", timelocks.removeAdapter, "seconds");
        // increaseTimelock (MUST BE LAST!)
        increaseVaultTimelock(vault, IVaultV2.increaseTimelock.selector, timelocks.increaseTimelock);
        console.log("- Did set 'increaseTimelock' timelock to", timelocks.increaseTimelock, "seconds");
    }

    function increaseVaultTimelock(IVaultV2 vault, bytes4 selector, uint256 duration) internal {
        vault.submit(abi.encodeCall(vault.increaseTimelock, (selector, duration)));
        vault.increaseTimelock(selector, duration);
    }

    /// @notice Configure timelocks for MorphoMarketV1AdapterV2 functions
    /// @dev MORPHO LISTING REQUIREMENT: burnShares timelock must be >= 3 days
    ///
    ///      The adapter has its own independent timelock system separate from the vault.
    ///      Key functions that need timelocks:
    ///      - burnShares: Prevents immediate share burning (protects against manipulation)
    ///      - setSkimRecipient: Controls who receives skimmed tokens
    ///      - abdicate: Permanently disables functions
    ///
    ///      IMPORTANT: increaseTimelock.selector must be configured LAST because once timelocked,
    ///      subsequent calls require waiting for the timelock to expire.
    function configureAdapterTimelocks(IMorphoMarketV1AdapterV2 adapter) internal {
        AdapterTimelocks memory timelocks = getAdapterTimelocks();
        // abdicate
        increaseAdapterTimelock(adapter, IMorphoMarketV1AdapterV2.abdicate.selector, timelocks.abdicate);
        console.log("- Did set 'abdicate' timelock to", timelocks.abdicate, "seconds");
        // setSkimRecipient
        increaseAdapterTimelock(adapter, IMorphoMarketV1AdapterV2.setSkimRecipient.selector, timelocks.setSkimRecipient);
        console.log("- Did set 'setSkimRecipient' timelock to", timelocks.setSkimRecipient, "seconds");
        // burnShares
        increaseAdapterTimelock(adapter, IMorphoMarketV1AdapterV2.burnShares.selector, timelocks.burnShares);
        console.log("- Did set 'burnShares' timelock to", timelocks.burnShares, "seconds");
        // increaseTimelock (MUST BE LAST!)
        increaseAdapterTimelock(adapter, IMorphoMarketV1AdapterV2.increaseTimelock.selector, timelocks.increaseTimelock);
        console.log("- Did set 'increaseTimelock' timelock to", timelocks.increaseTimelock, "seconds");
    }

    function increaseAdapterTimelock(
        IMorphoMarketV1AdapterV2 adapter,
        bytes4 selector,
        uint256 timelockDuration
    ) internal {
        adapter.submit(abi.encodeCall(adapter.increaseTimelock, (selector, timelockDuration)));
        adapter.increaseTimelock(selector, timelockDuration);
    }

    /// @notice Validate that MarketParams match expected values
    function validateMarketParams(
        MarketParams memory marketParams, 
        address expLoanToken,
        address expCollateralToken, 
        address expIrm
    )
        internal
        pure
    {
        require(marketParams.loanToken == expLoanToken, "Market loanToken mismatch");
        require(marketParams.irm == expIrm, "Market IRM mismatch");
        require(marketParams.collateralToken == expCollateralToken, "Market collateralToken mismatch");
    }

    function validateFinalState(VaultV2 vault, IMorphoMarketV1AdapterV2 adapter, Config memory config) internal view {
        // Core params
        require(stringsEqual(vault.name(), config.name), "Vault name mismatch");
        require(stringsEqual(vault.symbol(), config.symbol), "Vault symbol mismatch");
        require(vault.owner() == config.owner, "Vault owner mismatch");
        require(vault.curator() == config.curator, "Vault curator mismatch");
        console.log("- Vault core params valid");
        // Adapter-related params
        require(vault.adapterRegistry() == config.adapterRegistry, "Vault adapterRegistry mismatch");
        require(vault.liquidityAdapter() == address(adapter), "Vault liquidityAdapter mismatch");
        require(bytes(vault.liquidityData()).length > 0, "Vault liquidityData is empty");
        console.log("- Vault adapter-related params valid");
        // Market-related params
        bytes32 collateralTokenId = keccak256(abi.encode("collateralToken", config.collateralToken));
        require(vault.absoluteCap(collateralTokenId) == config.collateralTokenCap, "Vault collateralToken cap mismatch");
        require(vault.relativeCap(collateralTokenId) == WAD, "Vault collateralToken relative cap mismatch");
        bytes32 adapterId = keccak256(abi.encode("this", address(adapter)));
        require(vault.absoluteCap(adapterId) == MAX_UINT128, "Vault adapter cap mismatch");
        require(vault.relativeCap(adapterId) == WAD, "Vault adapter relative cap mismatch");
        MarketParams memory marketParams = IMorpho(adapter.morpho()).idToMarketParams(Id.wrap(config.marketId));
        bytes32 marketParamsId = keccak256(abi.encode("this/marketParams", address(adapter), marketParams));
        require(vault.absoluteCap(marketParamsId) == config.marketCap, "Vault market cap mismatch");
        require(vault.relativeCap(marketParamsId) == WAD, "Vault market relative cap mismatch");
        console.log("- Vault market-related params valid");
        // Dead deposit
        require(vault.balanceOf(DEAD_ADDRESS) > 0, "No dead deposit made");
        console.log("- Vault dead deposit made");
        // Abdications
        require(vault.abdicated(IVaultV2.setAdapterRegistry.selector), "Vault adapterRegistry not abdicated");
        require(vault.abdicated(IVaultV2.setReceiveSharesGate.selector), "Vault receiveSharesGate not abdicated");
        require(vault.abdicated(IVaultV2.setSendSharesGate.selector), "Vault sendSharesGate not abdicated");
        require(vault.abdicated(IVaultV2.setReceiveAssetsGate.selector), "Vault receiveAssetsGate not abdicated");
        console.log("- Necessary vault abdications performed");
        // Vault timelocks
        VaultTimelocks memory vaultTimelocks = getVaultTimelocks();
        require(vault.timelock(IVaultV2.addAdapter.selector) == vaultTimelocks.addAdapter, "Vault addAdapter timelock mismatch");
        require(vault.timelock(IVaultV2.increaseAbsoluteCap.selector) == vaultTimelocks.increaseAbsoluteCap, "Vault increaseAbsoluteCap timelock mismatch");
        require(vault.timelock(IVaultV2.increaseRelativeCap.selector) == vaultTimelocks.increaseRelativeCap, "Vault increaseRelativeCap timelock mismatch");
        require(vault.timelock(IVaultV2.setForceDeallocatePenalty.selector) == vaultTimelocks.setForceDeallocatePenalty, "Vault setForceDeallocatePenalty timelock mismatch");
        require(vault.timelock(IVaultV2.abdicate.selector) == vaultTimelocks.abdicate, "Vault abdication timelock mismatch");
        require(vault.timelock(IVaultV2.removeAdapter.selector) == vaultTimelocks.removeAdapter, "Vault removeAdapter timelock mismatch");
        require(vault.timelock(IVaultV2.increaseTimelock.selector) == vaultTimelocks.increaseTimelock, "Vault increaseTimelock timelock mismatch");
        console.log("- Vault timelocks configured correctly");
        // Adapter timelocks
        AdapterTimelocks memory adapterTimelocks = getAdapterTimelocks();
        require(adapter.timelock(IMorphoMarketV1AdapterV2.abdicate.selector) == adapterTimelocks.abdicate, "Adapter abdication timelock mismatch");
        require(adapter.timelock(IMorphoMarketV1AdapterV2.setSkimRecipient.selector) == adapterTimelocks.setSkimRecipient, "Adapter setSkimRecipient timelock mismatch");
        require(adapter.timelock(IMorphoMarketV1AdapterV2.burnShares.selector) == adapterTimelocks.burnShares, "Adapter burnShares timelock mismatch");
        require(adapter.timelock(IMorphoMarketV1AdapterV2.increaseTimelock.selector) == adapterTimelocks.increaseTimelock, "Adapter increaseTimelock timelock mismatch");
        console.log("- Adapter timelocks configured correctly");
        // Fees
        require(vault.performanceFee() == config.performanceFee, "Vault performanceFee mismatch");
        require(vault.managementFee() == config.managementFee, "Vault managementFee mismatch");
        require(vault.performanceFeeRecipient() == config.feeRecipient, "Vault performanceFeeRecipient mismatch");
        require(vault.managementFeeRecipient() == config.feeRecipient, "Vault managementFeeRecipient mismatch");
        console.log("- Vault fees settings valid");
        // Permissions
        require(vault.owner() == config.owner, "Vault owner mismatch");
        require(vault.curator() == config.curator, "Vault curator mismatch");
        require(vault.isAllocator(config.allocator), "Vault allocator not set");
        if (config.sentinel != address(0)) {
            require(vault.isSentinel(config.sentinel), "Vault sentinel not set");
        }
        console.log("- Vault permissions configured correctly");
        address deployer = resolveDeployer();
        if (deployer != config.allocator) {
            require(!vault.isAllocator(deployer), "Deployer didn't renounce allocator role");
        }
        console.log("- Temporary permissions renounced by deployer");
    }

    function resolveDeployer() internal view returns (address) {
        return vm.envAddress("DEPLOYER");
    }

    function stringsEqual(string memory a, string memory b) internal pure returns (bool) {
        return keccak256(bytes(a)) == keccak256(bytes(b));
    }
}
