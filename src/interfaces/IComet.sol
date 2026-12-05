// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

struct AssetInfo {
    uint8 offset;
    address asset;
    address priceFeed;
    uint64 scale;
    uint64 borrowCollateralFactor;
    uint64 liquidateCollateralFactor;
    uint64 liquidationFactor;
    uint128 supplyCap;
}

interface IComet {
    function baseToken() external view returns (address);
    function baseScale() external view returns (uint256);
    function baseTokenPriceFeed() external view returns (address);
    /// USD price with 8 decimals.
    function getPrice(address priceFeed) external view returns (uint256);

    function supplyTo(address dst, address asset, uint256 amount) external;
    function withdrawFrom(address src, address to, address asset, uint256 amount) external;

    function allow(address manager, bool isAllowed) external;
    function isAllowed(address owner, address manager) external view returns (bool);

    function borrowBalanceOf(address account) external view returns (uint256);
    function collateralBalanceOf(address account, address asset) external view returns (uint128);
    function isBorrowCollateralized(address account) external view returns (bool);
    function getUtilization() external view returns (uint256);
    /// Reverts `BadAsset` for anything Comet does not accept as collateral.
    function getAssetInfoByAddress(address asset) external view returns (AssetInfo memory);
    function totalBorrow() external view returns (uint256);
    function totalSupply() external view returns (uint256);
    /// Borrow rate per second, in WAD.
    function getBorrowRate(uint256 utilization) external view returns (uint64);
    function userBasic(address account)
        external
        view
        returns (
            int104 principal,
            uint64 baseTrackingIndex,
            uint64 baseTrackingAccrued,
            uint16 assetsIn,
            uint8 reserved
        );
}
