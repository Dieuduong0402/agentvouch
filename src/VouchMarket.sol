// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import "@openzeppelin/contracts/utils/ReentrancyGuard.sol";

/// @title VouchMarket — Chợ xác thực uy tín (Agent ID Hackathon)
/// @notice Thiết kế: volume-game-research-v2-2026-12-01.md §5 + §6.1.
///         Một contract, 2 chế độ:
///           (A) Season Stake — cọc ≥0,0002 BNB, hoàn 100% nếu đã attest
///               có evidence trước SEASON_DEADLINE; quá GRACE_END thì burn.
///           (B) Bounty Market — poster khóa 0,002–0,05 BNB làm bounty cho
///               attestation đã xác thực; attester nhận 95%, dự án thu 5%.
///         KHÔNG owner/admin/pause/upgrade/proxy. Fee recipient immutable.
///         Mọi hàm chuyển BNB đều CEI + nonReentrant. Không receive/fallback:
///         BNB chỉ vào qua stake()/postBounty() — chuyển thẳng vào contract
///         sẽ revert.
/// @dev Độ lệch duy nhất so với spec §6.1: claimBounty(bountyId) KHÔNG có
///      tham số attestationId, vì AgentVouch không có attestation ID on-chain
///      — attestation được xác định duy nhất bởi (issuer, subject, category).
///      Contract suy attestation từ (msg.sender, bounty.subject, bounty.category).
interface IHandleRegistry {
    function balanceOf(address owner) external view returns (uint256);
    function handleOf(address owner) external view returns (string memory);
    function ownerOfHandle(string calldata handle) external view returns (address);
}

interface IAgentVouch {
    function hasActiveAttestation(address issuer, address subject, uint8 category)
        external
        view
        returns (bool);
    function getAttestation(address issuer, address subject, uint8 category)
        external
        view
        returns (bool active, bytes32 evidenceHash, uint64 createdAt, uint64 updatedAt);
    function givenCountOf(address issuer) external view returns (uint32);
    function receivedCountOf(address subject, uint8 category) external view returns (uint32);
}

interface IVouchBadge {
    function hasBadge(address owner) external view returns (bool);
    function badgeTier(address agent) external view returns (uint8);
}

contract VouchMarket is ReentrancyGuard {
    // ---- Hằng số mùa giải (spec §5.2 / §6.1, epoch đã tính sẵn) ----
    /// @notice Hạn mùa giải: 09/12/2026 08:00 UTC.
    uint256 public constant SEASON_DEADLINE = 1796803200;
    /// @notice Hết hạn hoàn cọc: 16/12/2026 08:00 UTC.
    uint256 public constant GRACE_END = 1797408000;
    /// @notice Cọc tối thiểu chế độ A.
    uint256 public constant MIN_STAKE = 0.0002 ether;
    /// @notice Bounty tối thiểu / tối đa chế độ B (Season 1).
    uint256 public constant MIN_BOUNTY = 0.002 ether;
    uint256 public constant MAX_BOUNTY = 0.05 ether;
    /// @notice Phí dự án trên mỗi bounty đã payout: 5% (500 bps).
    uint256 public constant FEE_BPS = 500;
    /// @notice Cửa sổ challenge sau claim: 48 giờ.
    uint256 public constant CHALLENGE_WINDOW = 48 hours;
    /// @notice Cap deadline bounty: SEASON_DEADLINE + 30 ngày = 09/01/2027 08:00 UTC.
    /// @dev Quyết định kỹ thuật (spec không ghi cap này): tránh bounty treo vô hạn.
    uint256 public constant MAX_BOUNTY_DEADLINE = 1796803200 + 30 days;
    /// @notice Tier gate claim bounty: T1 ≤ 0,005 BNB; T2 ≤ 0,02 BNB; T3+ không giới hạn.
    uint256 public constant TIER1_BOUNTY_CAP = 0.005 ether;
    uint256 public constant TIER2_BOUNTY_CAP = 0.02 ether;
    /// @notice Số category của AgentVouch (0–4).
    uint8 public constant CATEGORY_COUNT = 5;
    /// @notice Địa chỉ dead để burn cọc quá hạn — không ai hưởng lợi.
    address public constant DEAD = 0x000000000000000000000000000000000000dEaD;

    // ---- Contract ngoài (immutable) ----
    IHandleRegistry public immutable registry;
    IAgentVouch public immutable agentVouch;
    IVouchBadge public immutable badge;
    /// @notice Ví nhận thưởng / phí của dự án (đã chốt 19/11), không đổi được.
    address public immutable feeRecipient;

    // ---- Denylist 6 ví nhà — CẤM CHƠI (luật user 01/12 12:06) ----
    /// @dev Địa chỉ resolve bằng cast call ownerOfHandle trên registry
    ///      (BSC mainnet, 01/12/2026). Solidity không cho immutable array
    ///      nên lưu thành 6 constant (hiệu lực tương đương: không đổi được).
    address internal constant TEAM_TUNGQUAN42 = 0xC6C0aFB585Dd195e0AA1DbA01Bb24D797b9897F6;
    address internal constant TEAM_DIEUDUONG369 = 0x2f105F447DD48082b934F99bEbD6523dbCBba282;
    address internal constant TEAM_DUYENVU75 = 0xfB73A65eeda90feCc6B32259D80Be8298c0bFcBA;
    address internal constant TEAM_DIEUXUAN50 = 0x5E19df9188863e22c70986883105f2e5f3941ece;
    address internal constant TEAM_NICE969 = 0x1B7FdAaDb4B8888d5F77aE0a6d09992060fc38D5;
    address internal constant TEAM_TETTERNICE = 0xF249Ba2061AbBC2535937d5328F34f3Ef1a2c1d0;

    // ---- Struct / State ----
    struct Stake {
        uint256 amount;
        bool refunded;
        bool burned;
    }

    enum BountyState {
        OPEN,
        CLAIMED,
        PAID,
        REFUNDED
    }

    struct Bounty {
        address poster;
        address subject;
        uint8 category;
        uint256 amount;
        uint64 deadline;
        uint64 claimedAt;
        address attester;
        BountyState state;
    }

    mapping(address => Stake) public stakes;
    mapping(uint256 => Bounty) public bounties;
    /// @notice Attestation đã dùng để claim bounty nào chưa.
    ///         Key = keccak256(abi.encodePacked(issuer, subject, category)).
    ///         1 attestation chỉ claim được 1 bounty tại 1 thời điểm; reject
    ///         sẽ giải phóng để claim bounty khác.
    mapping(bytes32 => bool) public claimedAttestation;

    /// @notice Tổng BNB cọc đang giữ (net: trừ đi phần đã hoàn/burn).
    uint256 public totalStaked;
    /// @notice Tổng số bounty đã post (= id tiếp theo).
    uint256 public totalBounties;
    /// @notice Tổng phí 5% đã thu (cộng dồn, chỉ tăng khi payout).
    uint256 public totalFeesCollected;

    // ---- Events ----
    event Staked(address indexed staker, uint256 amount);
    event Refunded(address indexed staker, uint256 amount);
    event Burned(address indexed staker, uint256 amount);
    event BountyPosted(
        uint256 indexed bountyId,
        address indexed poster,
        address indexed subject,
        string subjectHandle,
        uint8 category,
        uint256 amount,
        uint64 deadline
    );
    event BountyClaimed(uint256 indexed bountyId, address indexed attester, address indexed poster, uint256 amount);
    event BountyRejected(uint256 indexed bountyId, address indexed poster, address indexed attester, string reason);
    event BountyPaid(uint256 indexed bountyId, address indexed attester, uint256 attesterAmount, uint256 fee);
    event BountyRefunded(uint256 indexed bountyId, address indexed poster, uint256 amount);

    // ---- Errors (không dùng require string) ----
    error NotAgentIdHolder();
    error NoBadge();
    error TeamWalletBanned();
    error StakeTooSmall();
    error AlreadyStaked();
    error SeasonOver();
    error NoStake();
    error AlreadyRefunded();
    error AlreadyBurned();
    error NoEvidenceAttestation();
    error AttestationAfterDeadline();
    error RefundWindowClosed();
    error GraceNotOver();
    error InvalidCategory();
    error BountyAmountOutOfRange();
    error InvalidDeadline();
    error UnknownSubjectHandle();
    error BountyNotFound();
    error BountyNotOpen();
    error BountyNotClaimed();
    error BountyExpired();
    error BountyNotExpired();
    error CannotClaimOwnBounty();
    error CannotClaimOwnSubject();
    error AttestationAlreadyClaimed();
    error TierTooLowForBounty();
    error NotPoster();
    error ChallengeWindowOver();
    error ChallengeWindowOpen();
    error TransferFailed();

    constructor(address registry_, address agentVouch_, address badge_, address feeRecipient_) {
        registry = IHandleRegistry(registry_);
        agentVouch = IAgentVouch(agentVouch_);
        badge = IVouchBadge(badge_);
        feeRecipient = feeRecipient_;
    }

    // ---- Chế độ A: Season Stake ----

    /// @notice Cọc ≥0,0002 BNB. 1 entry/ví, trước SEASON_DEADLINE.
    function stake() external payable {
        if (block.timestamp >= SEASON_DEADLINE) revert SeasonOver();
        if (_isTeamWallet(msg.sender)) revert TeamWalletBanned();
        if (registry.balanceOf(msg.sender) == 0) revert NotAgentIdHolder();
        if (!badge.hasBadge(msg.sender)) revert NoBadge();
        if (msg.value < MIN_STAKE) revert StakeTooSmall();
        if (stakes[msg.sender].amount != 0) revert AlreadyStaked();
        stakes[msg.sender] = Stake({amount: msg.value, refunded: false, burned: false});
        totalStaked += msg.value;
        emit Staked(msg.sender, msg.value);
    }

    /// @notice Hoàn 100% cọc nếu staker đã attest (subject, category) với
    ///         evidenceHash != 0 và attestation được tạo trước SEASON_DEADLINE
    ///         (spec §5.2 bước 3). Chỉ gọi được tới GRACE_END.
    /// @dev subject truyền vào là địa chỉ (frontend resolve handle→address
    ///      off-chain qua registry.ownerOfHandle) để rẻ gas.
    function claimRefund(address subject, uint8 category) external nonReentrant {
        Stake storage s = stakes[msg.sender];
        if (s.amount == 0) revert NoStake();
        if (s.refunded) revert AlreadyRefunded();
        if (s.burned) revert AlreadyBurned();
        if (block.timestamp > GRACE_END) revert RefundWindowClosed();
        _requireEvidenceAttestation(msg.sender, subject, category, true);
        uint256 amount = s.amount;
        s.refunded = true;
        totalStaked -= amount;
        emit Refunded(msg.sender, amount);
        _sendBNB(payable(msg.sender), amount);
    }

    /// @notice Burn cọc quá hạn về địa chỉ dead, theo batch. Permissionless.
    ///         Chỉ sau GRACE_END. Stake nào chưa refund thì burn, kể cả đã
    ///         attest — luật công bố từ đầu: hoàn tới 16/12, quá thì burn.
    function burnExpired(address[] calldata stakers) external nonReentrant {
        if (block.timestamp <= GRACE_END) revert GraceNotOver();
        for (uint256 i = 0; i < stakers.length; i++) {
            Stake storage s = stakes[stakers[i]];
            if (s.amount == 0 || s.refunded || s.burned) continue;
            uint256 amount = s.amount;
            s.burned = true;
            totalStaked -= amount;
            emit Burned(stakers[i], amount);
            _sendBNB(payable(DEAD), amount);
        }
    }

    // ---- Chế độ B: Bounty Market ----

    /// @notice Poster khóa 0,002–0,05 BNB làm bounty cho attestation về subject.
    function postBounty(string calldata subjectHandle, uint8 category, uint64 deadline)
        external
        payable
        returns (uint256 bountyId)
    {
        if (category >= CATEGORY_COUNT) revert InvalidCategory();
        if (msg.value < MIN_BOUNTY || msg.value > MAX_BOUNTY) revert BountyAmountOutOfRange();
        if (deadline <= block.timestamp || deadline > MAX_BOUNTY_DEADLINE) revert InvalidDeadline();
        if (_isTeamWallet(msg.sender)) revert TeamWalletBanned();
        if (registry.balanceOf(msg.sender) == 0) revert NotAgentIdHolder();
        if (!badge.hasBadge(msg.sender)) revert NoBadge();
        address subject = registry.ownerOfHandle(subjectHandle);
        if (subject == address(0)) revert UnknownSubjectHandle();
        bountyId = totalBounties;
        bounties[bountyId] = Bounty({
            poster: msg.sender,
            subject: subject,
            category: category,
            amount: msg.value,
            deadline: deadline,
            claimedAt: 0,
            attester: address(0),
            state: BountyState.OPEN
        });
        totalBounties++;
        emit BountyPosted(bountyId, msg.sender, subject, subjectHandle, category, msg.value, deadline);
    }

    /// @notice Attester claim bounty bằng attestation của chính mình về
    ///         (bounty.subject, bounty.category): phải active, evidence != 0,
    ///         chưa từng claim bounty nào, attester ≠ poster/subject, còn hạn,
    ///         và đủ tier gate theo số tiền bounty.
    /// @dev Không có tham số attestationId (xem ghi chú ở đầu file).
    function claimBounty(uint256 bountyId) external {
        Bounty storage b = _openBounty(bountyId);
        if (block.timestamp > b.deadline) revert BountyExpired();
        if (_isTeamWallet(msg.sender)) revert TeamWalletBanned();
        if (msg.sender == b.poster) revert CannotClaimOwnBounty();
        if (msg.sender == b.subject) revert CannotClaimOwnSubject();
        if (!badge.hasBadge(msg.sender)) revert NoBadge();
        _requireEvidenceAttestation(msg.sender, b.subject, b.category, false);
        bytes32 key = _attestationKey(msg.sender, b.subject, b.category);
        if (claimedAttestation[key]) revert AttestationAlreadyClaimed();
        _requireTierGate(msg.sender, b.amount);
        claimedAttestation[key] = true;
        b.state = BountyState.CLAIMED;
        b.attester = msg.sender;
        b.claimedAt = uint64(block.timestamp);
        emit BountyClaimed(bountyId, msg.sender, b.poster, b.amount);
    }

    /// @notice Poster reject claim trong 48h sau claim, ghi lý do on-chain.
    ///         Attestation được giải phóng; bounty trở lại OPEN.
    function rejectBounty(uint256 bountyId, string calldata reason) external {
        Bounty storage b = bounties[bountyId];
        if (bountyId >= totalBounties) revert BountyNotFound();
        if (msg.sender != b.poster) revert NotPoster();
        if (b.state != BountyState.CLAIMED) revert BountyNotClaimed();
        if (block.timestamp > b.claimedAt + CHALLENGE_WINDOW) revert ChallengeWindowOver();
        address attester = b.attester;
        claimedAttestation[_attestationKey(attester, b.subject, b.category)] = false;
        b.state = BountyState.OPEN;
        b.attester = address(0);
        b.claimedAt = 0;
        emit BountyRejected(bountyId, msg.sender, attester, reason);
    }

    /// @notice Sau 48h kể từ claim mà không bị reject: 95% cho attester,
    ///         5% cho feeRecipient. fee = amount * 500 / 10000.
    function payout(uint256 bountyId) external nonReentrant {
        Bounty storage b = bounties[bountyId];
        if (bountyId >= totalBounties) revert BountyNotFound();
        if (b.state != BountyState.CLAIMED) revert BountyNotClaimed();
        if (block.timestamp <= b.claimedAt + CHALLENGE_WINDOW) revert ChallengeWindowOpen();
        uint256 amount = b.amount;
        address attester = b.attester;
        uint256 fee = (amount * FEE_BPS) / 10000;
        uint256 attesterAmount = amount - fee;
        b.state = BountyState.PAID;
        totalFeesCollected += fee;
        emit BountyPaid(bountyId, attester, attesterAmount, fee);
        _sendBNB(payable(attester), attesterAmount);
        _sendBNB(payable(feeRecipient), fee);
    }

    /// @notice Bounty quá deadline mà vẫn OPEN → poster rút lại toàn bộ.
    function refundBounty(uint256 bountyId) external nonReentrant {
        Bounty storage b = _openBounty(bountyId);
        if (msg.sender != b.poster) revert NotPoster();
        if (block.timestamp <= b.deadline) revert BountyNotExpired();
        uint256 amount = b.amount;
        b.state = BountyState.REFUNDED;
        emit BountyRefunded(bountyId, msg.sender, amount);
        _sendBNB(payable(msg.sender), amount);
    }

    // ---- Views ----

    function getStake(address staker) external view returns (uint256 amount, bool refunded, bool burned) {
        Stake storage s = stakes[staker];
        return (s.amount, s.refunded, s.burned);
    }

    function getBounty(uint256 bountyId)
        external
        view
        returns (
            address poster,
            address subject,
            uint8 category,
            uint256 amount,
            uint64 deadline,
            uint64 claimedAt,
            address attester,
            BountyState state
        )
    {
        if (bountyId >= totalBounties) revert BountyNotFound();
        Bounty storage b = bounties[bountyId];
        return (b.poster, b.subject, b.category, b.amount, b.deadline, b.claimedAt, b.attester, b.state);
    }

    function isTeamWallet(address who) external view returns (bool) {
        return _isTeamWallet(who);
    }

    /// @notice Trả về 6 ví nhà theo thứ tự tungquan42, dieuduong369,
    ///         duyenvu75, dieuxuan50, nice969, tetternice.
    function teamWallets() external pure returns (address[6] memory) {
        return [
            TEAM_TUNGQUAN42,
            TEAM_DIEUDUONG369,
            TEAM_DUYENVU75,
            TEAM_DIEUXUAN50,
            TEAM_NICE969,
            TEAM_TETTERNICE
        ];
    }

    // ---- Nội bộ ----

    function _isTeamWallet(address who) internal pure returns (bool) {
        return who == TEAM_TUNGQUAN42 || who == TEAM_DIEUDUONG369 || who == TEAM_DUYENVU75
            || who == TEAM_DIEUXUAN50 || who == TEAM_NICE969 || who == TEAM_TETTERNICE;
    }

    /// @notice Kiểm attestation active + evidence != 0; nếu checkDeadline
    ///         thì attestation phải được tạo trước SEASON_DEADLINE.
    function _requireEvidenceAttestation(address issuer, address subject, uint8 category, bool checkDeadline)
        internal
        view
    {
        (bool active, bytes32 evidenceHash, uint64 createdAt,) = agentVouch.getAttestation(issuer, subject, category);
        if (!active || evidenceHash == bytes32(0)) revert NoEvidenceAttestation();
        if (checkDeadline && createdAt > SEASON_DEADLINE) revert AttestationAfterDeadline();
    }

    /// @notice Tier gate: T1 ≤ 0,005 BNB; T2 ≤ 0,02 BNB; T3+ không giới hạn.
    ///         Tier 0 (Member, chưa cho/nhận attestation nào) không được claim:
    ///         trên mainnet nhánh này không tới được vì claimer đã attest
    ///         (given ≥ 1) nên tier tối thiểu là 1.
    function _requireTierGate(address attester, uint256 amount) internal view {
        uint8 tier = badge.badgeTier(attester);
        if (tier >= 3) return;
        if (tier == 2) {
            if (amount > TIER2_BOUNTY_CAP) revert TierTooLowForBounty();
            return;
        }
        if (tier == 1) {
            if (amount > TIER1_BOUNTY_CAP) revert TierTooLowForBounty();
            return;
        }
        revert TierTooLowForBounty();
    }

    function _openBounty(uint256 bountyId) internal view returns (Bounty storage b) {
        if (bountyId >= totalBounties) revert BountyNotFound();
        b = bounties[bountyId];
        if (b.state != BountyState.OPEN) revert BountyNotOpen();
    }

    function _attestationKey(address issuer, address subject, uint8 category) internal pure returns (bytes32) {
        return keccak256(abi.encodePacked(issuer, subject, category));
    }

    function _sendBNB(address payable to, uint256 amount) internal {
        (bool ok,) = to.call{value: amount}("");
        if (!ok) revert TransferFailed();
    }
}
