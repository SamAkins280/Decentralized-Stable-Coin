// SPDX-License-Identifier: MIT
// Layout of Contract:
// version
// imports
// errors
// interfaces, libraries, contracts
// Type declarations
// State variables
// Events
// Modifiers
// Functions

// Layout of Functions:
// constructor
// receive function (if exists)
// fallback function (if exists)
// external
// public
// internal
// private
// view & pure functions
pragma solidity ^0.8.18;

import {DecentralizedStableCoin} from "src/DecentralizedStableCoin.sol";
// import {ReentrancyGuard} from "@openzeppelin/contracts/security/ReentrancyGuard.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {AggregatorV3Interface} from "@chainlink/contracts/src/v0.8/interfaces/AggregatorV3Interface.sol";
import {OracleLib} from "./libraries/OracleLib.sol";

/*
 * @author DeFi AK
 * @title DSCEngine
 * The system is designed to be as minimal as possible, and have the tokens maintain a 1 token == 1 USD peg.
 * This stablecoin has the properties:
 * - Exogenous collateral (ETH, BTC)
 * Dollar pegged
 * - Algorithmitic stable
 * 
 * It is similar to DAI if DAI had no governance, no fees, and was backed by wETH and wBTC.
 * Our DSC system will be overcollateralized at all times. At no point should the value of all collateral <= the $ backed value of all DSC. 
 *@notice This contract is the core of the DSC System. It handles all the logic for minting and redeeming DSC, as well as depositing 
 * and withdrawing collateral.

 @notice This contract is very loosely based on the MakerDAO DSS (DAI) system.
*/

contract DSCEngine {
    /*//////////////////////////////////////////////////////////////
                                ERRORS
    //////////////////////////////////////////////////////////////*/
    error DSCEngine__NeedsMoreThanZero();
    error DSCEngine__TokenAddressesAndPriceFeedAddressesMustBeSameLength();
    error DSCEngine__NotAllowedToken();
    error DSCEngine__TranferFailed();
    error DSCEngine__BreaksHelthFactor(uint256 healthFactor);
    error DSCEngine__MintFailed();
    error DSCEngine__HealthFactorOkay();
    error DSCEngine__HealthFactorNotImproved();

    /*//////////////////////////////////////////////////////////////
                                TYPES
    //////////////////////////////////////////////////////////////*/
    using OracleLib for AggregatorV3Interface;
    /*//////////////////////////////////////////////////////////////
                                STATE VARIABLES
    //////////////////////////////////////////////////////////////*/

    mapping(address token => address priceFeed) private s_priceFeeds; // token address -> price feed address
    mapping(address user => mapping(address token => uint256 amount)) private s_collateralDeposited; // user address -> (token address -> amount)
    mapping(address user => uint256 amountDscMinted) private s_dscMinted; // user address -> amount of DSC minted

    address[] private s_collateralTokens;
    DecentralizedStableCoin private immutable i_dsc;
    uint256 private constant ADDITIONAL_FEED_PRECISION = 1e10; // to bring the price feed to 18 decimals
    uint256 private constant PRECISON = 1e18;
    uint256 private constant LIQUIDATION_THRESHOLD = 50; // 200% overcollateralized
    uint256 private constant LIQUIDATION_PRECISION = 100;
    uint256 private constant MIN_HEALTH_FACTOR = 1e18;
    uint256 private constant LIQUIDATION_BONUS = 10; // 10% bonus for liquidators

    /*//////////////////////////////////////////////////////////////
                             EVENTS
    //////////////////////////////////////////////////////////////*/
    event CollateralDeposited(address indexed user, address indexed token, uint256 indexed amount);
    event CollateralRedeemed(
        address indexed redeemedFrom, address indexed redeemedTo, address indexed token, uint256 amount
    );

    /*//////////////////////////////////////////////////////////////
                                MODIFIERS
    //////////////////////////////////////////////////////////////*/
    modifier moreThanZero(uint256 amount) {
        if (amount == 0) {
            revert DSCEngine__NeedsMoreThanZero();
        }
        _;
    }

    modifier isAllowedToken(address token) {
        if (s_priceFeeds[token] == address(0)) {
            revert DSCEngine__NotAllowedToken();
        }
        _;
    }

    /*//////////////////////////////////////////////////////////////
                        FUNCTIONS
    //////////////////////////////////////////////////////////////*/
    constructor(address[] memory tokenAddresses, address[] memory priceFeedAddresses, address dscAddress) {
        if (tokenAddresses.length != priceFeedAddresses.length) {
            revert DSCEngine__TokenAddressesAndPriceFeedAddressesMustBeSameLength();
        }
        for (uint256 i = 0; i < tokenAddresses.length; i++) {
            s_priceFeeds[tokenAddresses[i]] = priceFeedAddresses[i];
            s_collateralTokens.push(tokenAddresses[i]);
        }
        i_dsc = DecentralizedStableCoin(dscAddress);
    }

    /*//////////////////////////////////////////////////////////////
                        EXTERNAL FUNCTIONS
    //////////////////////////////////////////////////////////////*/
    /*
      * @param tokenCollateralAddress The address of the token to deposit as collateral (wETH, wBTC)
      * @param amountCollateral The amount of collateral to deposit
      * @param amountDscToMint The amount of DSC to mint
      * @notice This function deposits collateral and mints DSC in one transaction
    */
    function depositColAndMintDsc(address tokenCollateralAddress, uint256 amountCollateral, uint256 amountDscToMint)
        external
    {
        depositCollateral(tokenCollateralAddress, amountCollateral);
        mintDsc(amountDscToMint);
    }

    /*@notice follows CEI pattern - checks in modifier
    * @param tokenCollateral The address of the token to deposit as collateral (wETH, wBTC)
    * @param amountCollateral The amount of collateral to deposit
    */
    function depositCollateral(address tokenCollateral, uint256 amountCollateral)
        public
        moreThanZero(amountCollateral)
        isAllowedToken(tokenCollateral)
    {
        s_collateralDeposited[msg.sender][tokenCollateral] += amountCollateral;
        // after updating state, we emit the event
        emit CollateralDeposited(msg.sender, tokenCollateral, amountCollateral);
        bool success = IERC20(tokenCollateral).transferFrom(msg.sender, address(this), amountCollateral);
        if (!success) {
            revert DSCEngine__TranferFailed();
        }
    }

    /* @param tokenCollateralAddress The address of the token to redeem as collateral (wETH, wBTC)
      * @param amountCollateral The amount of collateral to redeem
      * @param amountToBurn The amount of DSC to burn
      * @notice This function burns DSC and redeems collateral in one transaction
    */
    function redeemCollateralForDsc(address tokenCollateralAddress, uint256 amountCollateral, uint256 amountToBurn)
        public
    {
        burnDsc(amountToBurn);
        redeemCollateral(tokenCollateralAddress, amountCollateral);
    }

    // in order to redeem collateral
    // 1. health factor must be > 1 after collateral pulled
    // DRY: Don't repeat yourself
    function redeemCollateral(address tokenCollateralAddress, uint256 amountCollateral)
        public
        moreThanZero(amountCollateral)
    {
        _redeemCollateral(msg.sender, msg.sender, tokenCollateralAddress, amountCollateral);
        _returnIfHealthFactorIsBroken(msg.sender);
    }

    /* @notice follows CEI pattern - checks in modifier
    * @param amountDscToMint The amount of DSC to mint
    *@notice They must have more collateral value than the minimum threshold
    */
    function mintDsc(uint256 amountDscToMint) public moreThanZero(amountDscToMint) {
        // we added the DSC wanted to mint to the users total minted
        s_dscMinted[msg.sender] += amountDscToMint;
        // if they minted too much and health factor is broken, revert
        _returnIfHealthFactorIsBroken(msg.sender);
        bool minted = i_dsc.mint(msg.sender, amountDscToMint);
        if (!minted) {
            revert DSCEngine__MintFailed();
        }
    }

    function burnDsc(uint256 amount) public moreThanZero(amount) {
        _burnDsc(amount, msg.sender, msg.sender);
        _returnIfHealthFactorIsBroken(msg.sender); // i don't thing this is needed
    }

    // if someone is almost undercollateralized, we will pay you to liquidate them!

    // $100 ETH backing $50 DSC
    // $20 ETH backing $50 DSC -> which isn't worth $1!!!

    // if $75 backing $50 DSC has break the health factor
    // a liquidator take $75 ETH backing and burns off the $50 DSC

    /* @param collateral The address of the collateral to liquidate (wETH, wBTC) from the user
      * @param user The user to liquidate. who has broken the health factor. Thier _healthFactor < MIN_HEALTH_FACTOR
      * @param debtToCover The amount of DSC to burn to improve the users health factor
      * @notice This function liquidates a user that is below the minimum health factor
      * @notice The liquidator gets a liquidation bonus for performing this service
      * @notice This function working assumes the protocol will be roughly 200% overcollateralized at all times
      * @notice  A known bug would be if the protocol were 100% or less collateralized, then will woundn't be able to incentivised the
      * liquidators to perform the liquidation.
      * For example, if the price of the collateral plummeted before anyone could be liquidated.
      *
      * Follow CEI pattern
    */
    function liquidate(address collateral, address user, uint256 debtToCover) external moreThanZero(debtToCover) {
        // first we need to check the health factor of the user, are they even liquidatable?
        uint256 startingUserHealthFactor = _healthFactor(user);
        if (startingUserHealthFactor >= MIN_HEALTH_FACTOR) {
            revert DSCEngine__HealthFactorOkay();
        }

        // we want to burn their DSC "debt"
        // we want to take their collateral
        // Bad user: $140 ETH , $100 DSC
        // debtToCover = $100
        // $100 of DSC = ?? ETH. i.e how much of ETH worth $100
        // $0.5
        uint256 tokenAmountFromDebtCovered = getTokenAmountFromUsd(collateral, debtToCover);
        // and give them 10% bonus
        // so we are giving the liquidator $110 of WETH for 100 DSC
        // we should implement a feature to liquidate in the event the protocol is insolvent
        // And sweep extra amount into a treasury
        // 0.05 * 0.1 = 0.005
        uint256 bonusCollateral = (tokenAmountFromDebtCovered * LIQUIDATION_BONUS) / LIQUIDATION_PRECISION;
        uint256 totalCollateralToRedeem = tokenAmountFromDebtCovered + bonusCollateral;
        _redeemCollateral(user, msg.sender, collateral, totalCollateralToRedeem);
        // we burn the DSC
        _burnDsc(debtToCover, user, msg.sender);

        uint256 endingUserHealthFactor = _healthFactor(user);
        if (endingUserHealthFactor <= startingUserHealthFactor) {
            revert DSCEngine__HealthFactorNotImproved();
        }

        _returnIfHealthFactorIsBroken(msg.sender);
    }

    // function getHealthFactor() external view  {}

    /*//////////////////////////////////////////////////////////////
                   PRIVTAE AND INTERNAL VIEW FUNCTIONS
    //////////////////////////////////////////////////////////////*/

    /*   
    *@dev Low-level internal function, do not call unless the function calling it is checking the health factor being broken 
    */
    function _burnDsc(uint256 amountDscToBurn, address onBehalfOf, address dscFrom) private {
        s_dscMinted[onBehalfOf] -= amountDscToBurn;
        bool success = i_dsc.transferFrom(dscFrom, address(this), amountDscToBurn);
        if (!success) {
            revert DSCEngine__TranferFailed();
        }
        i_dsc.burn(amountDscToBurn);
    }

    function _redeemCollateral(address from, address to, address tokenCollateralAddress, uint256 amountCollateral)
        private
    {
        s_collateralDeposited[from][tokenCollateralAddress] -= amountCollateral;
        emit CollateralRedeemed(from, to, tokenCollateralAddress, amountCollateral);
        bool success = IERC20(tokenCollateralAddress).transfer(to, amountCollateral);
        if (!success) {
            revert DSCEngine__TranferFailed();
        }
    }

    function _getAccountInformation(address user)
        private
        view
        returns (uint256 totalDscMinted, uint256 collateralValueInUsd)
    {
        totalDscMinted = s_dscMinted[user];
        collateralValueInUsd = getAccountCollateralValue(user);
    }

    /* @notice Returns how close to liquidation a user is
     * if a user is below 1, then they can be liquidated
    */
    function _healthFactor(address user) private view returns (uint256) {
        // we need the total DSC minted
        // we need the collateral value
        (uint256 totalDscMinted, uint256 collateralValueInUsd) = _getAccountInformation(user);
        // 150 ETH / 100 DSC = 1.5
        // 150 * 50 = 7500 /100 = (75 / 100 DSC) < 1
        return _calculateHealthFactor(totalDscMinted, collateralValueInUsd);
    }

    //1. CHECK health factor (do they have enough collateral?)
    //2. if not, revert
    function _returnIfHealthFactorIsBroken(address user) internal view {
        uint256 userHealthFactor = _healthFactor(user);
        if (userHealthFactor < MIN_HEALTH_FACTOR) {
            revert DSCEngine__BreaksHelthFactor(userHealthFactor);
        }
    }

    function _calculateHealthFactor(uint256 totalDscMinted, uint256 collateralValueInUsd)
        internal
        pure
        returns (uint256)
    {
        if (totalDscMinted == 0) return type(uint256).max;
        uint256 collateralAdjustedForThreshold = (collateralValueInUsd * LIQUIDATION_THRESHOLD) / LIQUIDATION_PRECISION;
        return (collateralAdjustedForThreshold * PRECISON) / totalDscMinted;
    }

    /*//////////////////////////////////////////////////////////////
                   PUBLIC AND EXTERNAL VIEW FUNCTIONS
    //////////////////////////////////////////////////////////////*/
    function getTokenAmountFromUsd(address token, uint256 usdAmountInWei) public view returns (uint256) {
        AggregatorV3Interface priceFeed = AggregatorV3Interface(s_priceFeeds[token]);
        (, int256 price,,,) = priceFeed.staleCheckLatestRoundData(); // returned 1e8
        return (usdAmountInWei * PRECISON) / (uint256(price) * ADDITIONAL_FEED_PRECISION); // to bring it to 1e18
    }

    function getAccountCollateralValue(address user) public view returns (uint256 totalCollateralValueInUsd) {
        for (uint256 i = 0; i < s_collateralTokens.length; i++) {
            address token = s_collateralTokens[i];
            uint256 amount = s_collateralDeposited[user][token];
            totalCollateralValueInUsd += getUsdValue(token, amount);
        }
        return totalCollateralValueInUsd;
    }

    function getUsdValue(address token, uint256 amount) public view returns (uint256) {
        AggregatorV3Interface priceFeed = AggregatorV3Interface(s_priceFeeds[token]);
        (, int256 price,,,) = priceFeed.staleCheckLatestRoundData(); // returned 1e8
        return ((uint256(price) * ADDITIONAL_FEED_PRECISION) * amount) / PRECISON; // to bring it to 1e18
    }

    /*//////////////////////////////////////////////////////////////
                GETTER-FUNCTIONS
    //////////////////////////////////////////////////////////////*/
    function getAccountInformation(address user)
        external
        view
        returns (uint256 totalDscMinted, uint256 collateralValueInUsd)
    {
        (totalDscMinted, collateralValueInUsd) = _getAccountInformation(user);
    }

    function calculateHealthFactor(address user) external view returns (uint256) {
        (uint256 totalDscMinted, uint256 collateralValueInUsd) = _getAccountInformation(user);
        return _calculateHealthFactor(totalDscMinted, collateralValueInUsd);
    }

    function getCollateralTokens() external view returns (address[] memory) {
        return s_collateralTokens;
    }

    function getCollateralBalanceOfUser(address user, address token) external view returns (uint256) {
        return s_collateralDeposited[user][token];
    }

    function getCollateralTokenPriceFeed(address token) external view returns (address) {
        return s_priceFeeds[token];
    }
}
