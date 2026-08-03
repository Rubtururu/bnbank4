// SPDX-License-Identifier: MIT
pragma solidity 0.8.20;

import "@openzeppelin/contracts@4.9.6/security/ReentrancyGuard.sol";
import "@openzeppelin/contracts@4.9.6/security/Pausable.sol";
import "@openzeppelin/contracts@4.9.6/access/Ownable.sol";

/**
 * @title BNBDividendBank
 * @notice Banco de depositos de BNB con dividendos diarios, rifa diaria de 10 premios
 *         y subasta de cuenta atras con reparto entre los ultimos 10 participantes.
 *
 * @dev IMPORTANTE - LEER ANTES DE DESPLEGAR EN MAINNET:
 *  1. Los dividendos de este protocolo NO provienen de ningun rendimiento externo
 *     (trading, staking, revenue de producto). Provienen exclusivamente de las
 *     comisiones que pagan los propios usuarios al depositar/retirar/hacer compound
 *     y al participar en rifa/subasta. Es un sistema de redistribucion entre
 *     participantes, no un producto de rendimiento real. El rendimiento efectivo de
 *     cualquier usuario depende de que sigan entrando comisiones nuevas.
 *  2. La seleccion de ganadores de la rifa combina 3 blockhashes recientes (no uno
 *     solo) como fuente de pseudoaleatoriedad, para que manipular el resultado exija
 *     controlar varios bloques consecutivos en vez de uno. Esto ELEVA el coste de un
 *     ataque pero NO lo elimina: un validador (o coalicion de validadores) con
 *     capacidad de producir varios bloques seguidos podria seguir intentarlo. Para
 *     pools de premio grandes en produccion real, sustituir por Chainlink VRF u otro
 *     oraculo verificable -- es la unica solucion que elimina el riesgo del todo.
 *  3. La rifa y la subasta constituyen, en la mayoria de jurisdicciones, juegos de
 *     azar/apuestas y pueden estar sujetas a regulacion de juego (licencias,
 *     restricciones geograficas, edad minima) independientemente de que el codigo
 *     sea auditable on-chain. Esto es responsabilidad legal de quien despliega el
 *     contrato, no un asunto que el codigo resuelva.
 *  4. Todas las reglas economicas (porcentajes, comisiones) son inmutables tras el
 *     despliegue, tal como se pidio. Revisar los valores en el constructor con
 *     cuidado: no hay forma de corregirlos despues.
 */
contract BNBDividendBank is ReentrancyGuard, Pausable, Ownable {

    // ============================================================
    // ERRORES CUSTOM (gas-eficientes)
    // ============================================================
    error ZeroAmount();
    error BelowMinimumDeposit();
    error InsufficientDeposit();
    error NothingPending();
    error TransferFailed();
    error RoundNotOver();
    error RoundAlreadyClosed();
    error AuctionNotOver();
    error AuctionOver();
    error BidTooLow();
    error NoParticipants();
    error AlreadyClaimed();
    error InvalidRound();
    error SeasonNotOver();
    error SeasonOver();
    error AlreadyJoined();
    error NotJoined();
    error WrongEntryFee();
    error SeasonNotFinalized();
    error MaxEquipmentLevel();
    error InvalidSlot();
    error TooManyPlayers();
    error RoundExpired();
        error InvalidUsername();
    error InvalidAvatar();
    error LeaderboardSpotNotEarned();

    // ============================================================
    // CONSTANTES ECONOMICAS (inmutables - no se pueden cambiar)
    // ============================================================
    uint16 public constant DEPOSIT_TO_PRINCIPAL_BPS = 9000;   // 90.00%
    uint16 public constant DEPOSIT_TO_POOL_BPS      = 700;    // 7.00%
    uint16 public constant DEPOSIT_TO_CREATOR_BPS   = 300;    // 3.00%

    uint16 public constant WITHDRAW_FEE_BPS         = 500;    // 5.00% total
    uint16 public constant WITHDRAW_FEE_TO_POOL_BPS = 300;    // 3.00%
    uint16 public constant WITHDRAW_FEE_TO_CREATOR_BPS = 200; // 2.00%

    uint16 public constant BPS_DENOMINATOR = 10000;

    uint16 public constant DAILY_RATE_MAX_BPS = 100;  // 1.00%
    uint16 public constant DAILY_RATE_MIN_BPS = 80;   // 0.80%
    uint16 public constant DAILY_RATE_STEP_BPS = 5;   // 0.05% por paso

    uint256 public constant SECONDS_PER_DAY = 24 hours;
    uint256 public constant WINDOW_30_DAYS = 30;

    uint256 public constant ACC_PRECISION = 1e18;
    uint256 public constant MIN_DEPOSIT_AMOUNT = 0.001 ether; // deposito minimo por transaccion

    // Reparto de premios: 10 posiciones, en basis points sobre el bote (suma 10000)
    uint16[10] public PRIZE_SPLIT_BPS = [
        2500, 1800, 1400, 1100, 900, 700, 550, 450, 350, 250
    ];
    // 25+18+14+11+9+7+5.5+4.5+3.5+2.5 = 100.00%

    address public immutable creatorWallet;

    // ============================================================
    // PERFIL DE USUARIO (nombre + avatar de una galeria fija)
    // ============================================================
    // El avatar es un INDICE a una galeria fija de imagenes que vive en el
    // frontend (no una URL libre): permitir URLs arbitrarias abriria la puerta
    // a que alguien enlace contenido malicioso u ofensivo y se mostrara dentro
    // de la interfaz de otros usuarios. Con un indice acotado eso no es posible.
    uint256 public constant MAX_USERNAME_LENGTH = 20;
    uint256 public constant MAX_AVATAR_ID = 23; // 24 avatares posibles (0-23)

    struct Profile {
        string username;
        uint8 avatarId;
    }
    mapping(address => Profile) public profiles;

    // ============================================================
    // SISTEMA DE XP Y NIVEL (basado en actividad real, no es un token)
    // ============================================================
    // El XP es un simple contador de puntuacion para mostrar nivel/ranking;
    // no es transferible, no se puede comprar directamente y no representa
    // ningun derecho economico sobre el protocolo. Se gana por interactuar
    // de verdad con el banco/rifa/subasta/jefe mundial.
    uint256 public constant XP_PER_BNB_DEPOSITED = 100;   // por cada 1 BNB (bruto) depositado
    uint256 public constant XP_PER_BNB_CLAIMED = 50;      // por cada 1 BNB cobrado en dividendos
    uint256 public constant XP_PER_RAFFLE_TICKET = 10;    // por cada ticket de rifa comprado
    uint256 public constant XP_PER_AUCTION_BID = 20;      // por cada puja en la subasta
    uint256 public constant XP_PER_BOSS_DAMAGE_UNIT = 1;  // por cada unidad de daño asentada al jefe

    mapping(address => uint256) public totalXP;
    struct LifetimeActivity {
        uint256 raffleTickets;
        uint256 auctionBids;
        uint256 bossSeasonsJoined;
    }
    mapping(address => LifetimeActivity) public lifetimeActivity;

    // Leaderboards (XP global + daño del Jefe Mundial por temporada) comparten la
    // MISMA logica de insercion/reordenacion internamente (_updateBoard), usando
    // un "boardId": 0 para el leaderboard global de XP, seasonId (>=1, nunca
    // colisiona con 0) para el leaderboard de daño de cada temporada del jefe.
    // El leaderboard de XP NO se reordena automaticamente en cada accion (para no
    // encarecer depositos/claims/etc): hay que reclamar el puesto con
    // claimLeaderboardSpot(). El de daño del jefe si es automatico, porque solo
    // se toca en acciones ya de por si poco frecuentes (unirse/comprar equipo/asentar).
    uint256 public constant LEADERBOARD_SIZE = 50;
    uint256 private constant XP_BOARD_ID = 0;

    struct BoardEntry { address addr; uint256 score; }
    mapping(uint256 => BoardEntry[LEADERBOARD_SIZE]) private _boards;
    mapping(uint256 => mapping(address => uint256)) private _boardRank; // boardId => addr => rank 1-based

    /// @dev Inserta/reordena a `user` con puntuacion `score` dentro del leaderboard
    ///      `boardId`. Devuelve false sin revertir si no alcanza para entrar.
    function _updateBoard(uint256 boardId, address user, uint256 score) internal returns (bool) {
        BoardEntry[LEADERBOARD_SIZE] storage board = _boards[boardId];
        uint256 rank = _boardRank[boardId][user]; // 1-based; 0 = no esta dentro

        if (rank > 0) {
            uint256 i = rank - 1;
            while (i > 0 && board[i - 1].score < score) {
                board[i] = board[i - 1];
                _boardRank[boardId][board[i].addr] = i + 1;
                i--;
            }
            board[i] = BoardEntry(user, score);
            _boardRank[boardId][user] = i + 1;
            return true;
        }

        BoardEntry memory lastEntry = board[LEADERBOARD_SIZE - 1];
        if (lastEntry.addr != address(0) && lastEntry.score >= score) return false; // no entra

        if (lastEntry.addr != address(0)) _boardRank[boardId][lastEntry.addr] = 0;

        uint256 j = LEADERBOARD_SIZE - 1;
        while (j > 0 && (board[j - 1].addr == address(0) || board[j - 1].score < score)) {
            board[j] = board[j - 1];
            if (board[j].addr != address(0)) _boardRank[boardId][board[j].addr] = j + 1;
            j--;
        }
        board[j] = BoardEntry(user, score);
        _boardRank[boardId][user] = j + 1;
        return true;
    }

    // ============================================================
    // ESTADO - BANCO / DIVIDENDOS
    // ============================================================
    struct UserInfo {
        uint256 deposit;           // deposito actual (principal)
        uint256 rewardDebt;        // para el calculo accRewardPerShare
        uint256 lifetimeClaimed;   // dividendos cobrados historicos
        uint256 totalDeposited;    // suma historica de depositos brutos hechos
        uint256 totalWithdrawn;    // suma historica retirada (neta)
        uint256 totalCompounded;   // suma historica compuesta
        uint256 firstDepositAt;
        uint256 lastInteractionAt;
    }

    mapping(address => UserInfo) public users;
    address[] private _userList;              // solo para conteo, nunca se itera en logica critica
    mapping(address => bool) private _isKnownUser;
    mapping(address => uint8) public milestonesClaimed; // bitmap: bit i = hito i ya reclamado

    uint256 public totalPrincipal;      // TVL real en tesoro (suma de deposit de todos)
    uint256 public dividendPool;        // Dividend Pool - nunca se mezcla con tesoro
    uint256 public accRewardPerShare;   // acumulador, escalado por ACC_PRECISION

    uint256 public totalUsers;
    uint256 public totalGrossDepositedAllTime; // suma bruta historica de TODOS los depositos (incluye compounds)
    uint256 public totalDepositsCount;
    uint256 public totalWithdrawalsCount;
    uint256 public totalClaimsCount;
    uint256 public totalCompoundsCount;
    uint256 public totalDividendsDistributed;
    uint256 public totalCreatorEarnings;

    uint256 public maxDividendPoolEver;
    uint256 public minDividendPoolEver;
    uint256 public largestDeposit;
    uint256 public largestClaim;
    uint256 public largestCompound;
    uint256 public savingsModeEntries; // veces que ha entrado en modo ahorro

    uint256 public currentDailyRateBps = DAILY_RATE_MAX_BPS;
    uint256 public lastDistributionAt;
    bool public savingsModeActive;

    // Registro de ingresos diarios (comisiones que entran al pool) para la ventana de 30 dias
    uint256[WINDOW_30_DAYS] private _dailyIncomeRing;
    uint256[WINDOW_30_DAYS] private _dailyPayoutRing;
    uint256 public ringCursor;
    uint256 public daysRecorded; // hasta 30, para saber si ya hay ventana completa

    // ============================================================
    // ESTADO - RIFA DIARIA
    // ============================================================
    uint256 public immutable ticketPrice;
    uint256 public raffleRoundId;
    uint256 public raffleRoundStart;
    uint256 public raffleRoundPot;
    bool public raffleRoundClosed;

    // entradas de la ronda actual (una entrada por ticket comprado, permite pesos por cantidad)
    address[] private _raffleEntries;
    mapping(uint256 => mapping(address => uint256)) public raffleTicketsOf; // round => user => tickets
    mapping(uint256 => mapping(address => uint256)) public raffleClaimable; // round => user => premio pendiente
    mapping(uint256 => mapping(address => uint256)) public raffleWonAmount; // round => user => premio total ganado (no se resetea al reclamar)
    mapping(uint256 => address[]) private _raffleWinnersByRound; // round => lista de ganadores en orden de premio
    uint256 public constant MAX_RAFFLE_ENTRIES = 5000; // limite de gas por ronda

    // ============================================================
    // ESTADO - SUBASTA DE CUENTA ATRAS
    // ============================================================
    uint256 public auctionRoundId;
    uint256 public auctionPot;
    uint256 public auctionCurrentBid;
    address public auctionCurrentLeader;
    uint256 public auctionDeadline;
    bool public auctionRoundClosed;
    uint256 public constant AUCTION_START_BID = 0.001 ether;
    uint256 public constant AUCTION_BID_STEP = 0.001 ether;
    uint256 public constant AUCTION_EXTENSION = 1 minutes;
    uint256 public constant AUCTION_INITIAL_DURATION = 30 minutes;

    address[] private _auctionLastBidders; // orden cronologico, cola de los ultimos 10
    mapping(uint256 => mapping(address => uint256)) public auctionClaimable;
    mapping(uint256 => mapping(address => uint256)) public auctionWonAmount; // round => user => premio total ganado (no se resetea al reclamar)
    mapping(uint256 => address[]) private _auctionWinnersByRound; // round => lista de ganadores en orden de premio

    // ============================================================
    // ESTADO - JEFE MUNDIAL (IDLE RPG)
    // ============================================================
    uint256 public constant SEASON_DURATION = 7 days;
    uint256 public constant BASE_HERO_POWER = 100;
    uint256 public constant EQUIPMENT_POWER_PER_LEVEL = 10;
    uint256 public constant EQUIPMENT_BASE_COST = 0.001 ether; // coste del nivel 1; cada nivel siguiente cuesta base*(nivel+1)
    uint256 public constant MAX_EQUIPMENT_LEVEL = 50; // por slot
    uint256 public constant MAX_BOSS_PLAYERS = 5000; // limite de gas por temporada
    uint256 public constant EQUIP_SLOT_COUNT = 4; // 0=arma 1=armadura 2=casco 3=botas
    uint256 public immutable bossEntryFee;

    struct BossPlayer {
        uint256 power;
        uint256 totalDamage;
        uint256 lastCheckpoint;
        bool joined;
    }

    uint256 public bossSeasonId = 1;
    uint256 public bossSeasonStart;
    uint256 public bossSeasonEnd;
    uint256 public bossPrizePool;
    uint256 public bossSeasonTotalDamage; // crece via settlement, se congela al finalizar
    uint256 public bossSettleCursor;

    mapping(uint256 => mapping(address => BossPlayer)) public bossPlayers; // season => user => datos
    mapping(uint256 => mapping(address => mapping(uint256 => uint256))) public bossEquipmentLevel; // season => user => slot => nivel
    mapping(uint256 => address[]) private _bossParticipants; // season => lista de jugadores (acotada)
    mapping(uint256 => uint256) public bossSeasonPrizePoolFinal; // valor congelado al finalizar cada temporada
    mapping(uint256 => uint256) public bossSeasonTotalDamageFinal; // idem
    mapping(uint256 => bool) public bossSeasonFinalizedByRound;
    mapping(uint256 => mapping(address => bool)) public bossPrizeClaimed;

    // ============================================================
    // EVENTOS
    // ============================================================
    event Deposit(address indexed user, uint256 grossAmount, uint256 toPrincipal, uint256 toPool, uint256 toCreator);
    event Withdraw(address indexed user, uint256 principalAmount, uint256 netPaid, uint256 toPool, uint256 toCreator);
    event Claim(address indexed user, uint256 amount);
    event Compound(address indexed user, uint256 grossAmount, uint256 toPrincipal, uint256 toPool, uint256 toCreator);
    event Distribution(uint256 amount, uint256 newAccRewardPerShare, uint256 rateBps, bool savingsMode);
    event ModeChanged(bool savingsModeActive, uint256 newRateBps);

    event RaffleTicketBought(uint256 indexed roundId, address indexed user, uint256 tickets, uint256 potContribution);
    event RaffleRoundClosed(uint256 indexed roundId, uint256 pot, address[10] winners, uint256[10] prizes);
    event RafflePrizeClaimed(uint256 indexed roundId, address indexed user, uint256 amount);

    event AuctionBid(uint256 indexed roundId, address indexed bidder, uint256 amount, uint256 newDeadline);
    event AuctionRoundClosed(uint256 indexed roundId, uint256 pot, address[] lastBidders, uint256[] prizes);
    event AuctionPrizeClaimed(uint256 indexed roundId, address indexed user, uint256 amount);

    event BossSeasonJoined(uint256 indexed seasonId, address indexed player, uint256 power);
    event BossEquipmentUpgraded(uint256 indexed seasonId, address indexed player, uint256 slot, uint256 newLevel, uint256 newPower, uint256 cost);
    event BossSeasonFinalized(uint256 indexed seasonId, uint256 prizePool, uint256 totalDamage);
    event BossPrizeClaimed(uint256 indexed seasonId, address indexed player, uint256 amount);

    event ProfileUpdated(address indexed user, string username, uint8 avatarId);
    event XPGained(address indexed user, uint256 amount, uint256 newTotal);
    event MilestoneClaimed(address indexed user, uint256 totalReward);
    event LeaderboardSpotClaimed(address indexed user, uint256 xp, uint256 rank);

    // ============================================================
    // CONSTRUCTOR
    // ============================================================
    constructor(address _creatorWallet, uint256 _ticketPrice, uint256 _bossEntryFee) {
        if (_creatorWallet == address(0)) revert ZeroAmount();
        creatorWallet = _creatorWallet;
        ticketPrice = _ticketPrice;
        bossEntryFee = _bossEntryFee;
        lastDistributionAt = block.timestamp;

        raffleRoundId = 1;
        raffleRoundStart = block.timestamp;

        auctionRoundId = 1;
        auctionDeadline = block.timestamp + AUCTION_INITIAL_DURATION;

        bossSeasonId = 1;
        bossSeasonStart = block.timestamp;
        bossSeasonEnd = block.timestamp + SEASON_DURATION;
    }

    // ============================================================
    // PERFIL DE USUARIO
    // ============================================================

    /// @notice Establece o cambia tu nombre de usuario y avatar. Gratis (solo gas).
    /// @param username Nombre visible, hasta MAX_USERNAME_LENGTH caracteres. No se
    ///        valida el contenido caracter a caracter (séria muy caro on-chain);
    ///        el frontend es responsable de sanear lo que muestra en pantalla.
    /// @param avatarId Indice 0-23 de la galeria fija de avatares del frontend.
    function setProfile(string calldata username, uint8 avatarId) external {
        bytes memory raw = bytes(username);
        if (raw.length == 0 || raw.length > MAX_USERNAME_LENGTH) revert InvalidUsername();
        if (avatarId > MAX_AVATAR_ID) revert InvalidAvatar();

        profiles[msg.sender] = Profile({username: username, avatarId: avatarId});
        emit ProfileUpdated(msg.sender, username, avatarId);
    }

    // ============================================================
    // SISTEMA DE XP Y NIVEL
    // ============================================================

    function _addXP(address user, uint256 amount) internal {
        if (amount == 0) return;
        uint256 newTotal = totalXP[user] + amount;
        totalXP[user] = newTotal;
        emit XPGained(user, amount, newTotal);
    }

    // NOTA: el "nivel" no se calcula on-chain a proposito, para ahorrar tamaño
    // de bytecode (el contrato ya iba muy justo del limite de 24576 bytes de
    // EIP-170). Es una formula pura y publica: nivel = floor(sqrt(xp / 100)) + 1,
    // exactamente igual de "real" calculada en el frontend a partir de totalXP
    // (que si es el dato on-chain autentico) que si viviera en el contrato.

    // ============================================================
    // LEADERBOARD GLOBAL DE XP (top 50, actualizacion manual por gas)
    // ============================================================
    // Insertar/reordenar un array de 50 posiciones puede costar bastante gas en
    // el peor caso (hasta 50 escrituras de storage). Si esto se hiciera en cada
    // deposito/claim/etc, esas acciones basicas se encarecerian para todo el
    // mundo. Por eso el XP se acumula siempre automaticamente y gratis, pero
    // el hueco en el leaderboard hay que "reclamarlo" explicitamente llamando a
    // esta funcion (uno mismo, o cualquiera en nombre de otro jugador, estilo
    // keeper) cuando se quiera que la clasificacion refleje el XP actual.

    /// @notice Intenta insertar/reordenar a `user` en el leaderboard global de XP
    ///         segun su XP actual. Revierte si su XP no alcanza para entrar entre
    ///         los LEADERBOARD_SIZE mejores (para no gastar gas en una llamada inutil).
    function claimLeaderboardSpot(address user) external {
        uint256 xp = totalXP[user];
        if (!_updateBoard(XP_BOARD_ID, user, xp)) revert LeaderboardSpotNotEarned();
        emit LeaderboardSpotClaimed(user, xp, _boardRank[XP_BOARD_ID][user]);
    }

    /// @dev Lectura generica de cualquier leaderboard (XP global o daño de una temporada).
    function _readBoard(uint256 boardId) internal view returns (address[] memory addrs, uint256[] memory scores) {
        addrs = new address[](LEADERBOARD_SIZE);
        scores = new uint256[](LEADERBOARD_SIZE);
        for (uint256 i = 0; i < LEADERBOARD_SIZE; i++) {
            addrs[i] = _boards[boardId][i].addr;
            scores[i] = _boards[boardId][i].score;
        }
    }

    /// @notice Leaderboard global de XP: direcciones y su XP, en orden (huecos = address(0)/0).
    function getXPLeaderboard() external view returns (address[] memory addrs, uint256[] memory xps) {
        return _readBoard(XP_BOARD_ID);
    }


    // ============================================================
    // BANCO: DEPOSIT / WITHDRAW / CLAIM / COMPOUND
    // ============================================================
    function deposit() external payable nonReentrant whenNotPaused {
        if (msg.value < MIN_DEPOSIT_AMOUNT) revert BelowMinimumDeposit();
        if (msg.value > largestDeposit) largestDeposit = msg.value;
        _deposit(msg.sender, msg.value, false);
    }

    function _deposit(address user, uint256 grossAmount, bool isCompound) internal {
        if (grossAmount == 0) revert ZeroAmount();

        _settlePending(user); // asienta rewardDebt antes de tocar el deposito

        uint256 toPrincipal = (grossAmount * DEPOSIT_TO_PRINCIPAL_BPS) / BPS_DENOMINATOR;
        uint256 toPool = (grossAmount * DEPOSIT_TO_POOL_BPS) / BPS_DENOMINATOR;
        uint256 toCreator = grossAmount - toPrincipal - toPool; // resto exacto, evita residuos por redondeo

        UserInfo storage u = users[user];
        if (u.firstDepositAt == 0) {
            u.firstDepositAt = block.timestamp;
        }
        if (!_isKnownUser[user]) {
            _isKnownUser[user] = true;
            _userList.push(user);
            totalUsers += 1;
        }

        u.deposit += toPrincipal;
        u.totalDeposited += grossAmount;
        totalGrossDepositedAllTime += grossAmount;
        u.lastInteractionAt = block.timestamp;
        u.rewardDebt = (u.deposit * accRewardPerShare) / ACC_PRECISION;
        _addXP(user, (grossAmount * XP_PER_BNB_DEPOSITED) / 1 ether);

        totalPrincipal += toPrincipal;
        dividendPool += toPool;
        totalCreatorEarnings += toCreator;
        _recordIncome(toPool);

        if (toCreator > 0) {
            (bool ok, ) = creatorWallet.call{value: toCreator}("");
            if (!ok) revert TransferFailed();
        }

        if (isCompound) {
            u.totalCompounded += grossAmount;
            totalCompoundsCount += 1;
            emit Compound(user, grossAmount, toPrincipal, toPool, toCreator);
        } else {
            totalDepositsCount += 1;
            emit Deposit(user, grossAmount, toPrincipal, toPool, toCreator);
        }
    }

    function withdraw(uint256 amount) external nonReentrant whenNotPaused {
        UserInfo storage u = users[msg.sender];
        if (amount == 0) revert ZeroAmount();
        if (amount > u.deposit) revert InsufficientDeposit();

        _settlePending(msg.sender);

        u.deposit -= amount;
        u.rewardDebt = (u.deposit * accRewardPerShare) / ACC_PRECISION;
        u.lastInteractionAt = block.timestamp;
        totalPrincipal -= amount;

        uint256 fee = (amount * WITHDRAW_FEE_BPS) / BPS_DENOMINATOR;
        uint256 toPool = (amount * WITHDRAW_FEE_TO_POOL_BPS) / BPS_DENOMINATOR;
        uint256 toCreator = fee - toPool;
        uint256 netPaid = amount - fee;

        u.totalWithdrawn += netPaid;
        totalWithdrawalsCount += 1;
        dividendPool += toPool;
        totalCreatorEarnings += toCreator;
        _recordIncome(toPool);

        (bool okUser, ) = msg.sender.call{value: netPaid}("");
        if (!okUser) revert TransferFailed();
        if (toCreator > 0) {
            (bool okCreator, ) = creatorWallet.call{value: toCreator}("");
            if (!okCreator) revert TransferFailed();
        }

        emit Withdraw(msg.sender, amount, netPaid, toPool, toCreator);
    }

    function claim() external nonReentrant whenNotPaused {
        _settlePending(msg.sender);
        UserInfo storage u = users[msg.sender];
        uint256 pending = _pendingOf(msg.sender);
        if (pending == 0) revert NothingPending();

        u.rewardDebt = (u.deposit * accRewardPerShare) / ACC_PRECISION;
        u.lifetimeClaimed += pending;
        u.lastInteractionAt = block.timestamp;
        totalClaimsCount += 1;
        if (pending > largestClaim) largestClaim = pending;
        _addXP(msg.sender, (pending * XP_PER_BNB_CLAIMED) / 1 ether);

        (bool ok, ) = msg.sender.call{value: pending}("");
        if (!ok) revert TransferFailed();

        emit Claim(msg.sender, pending);
    }

    function compound() external nonReentrant whenNotPaused {
        UserInfo storage u = users[msg.sender];
        uint256 pending = _pendingOf(msg.sender);
        if (pending == 0) revert NothingPending();

        u.rewardDebt = (u.deposit * accRewardPerShare) / ACC_PRECISION;
        u.lifetimeClaimed += pending; // se contabiliza como cobrado y reinvertido
        if (pending > largestCompound) largestCompound = pending;

        _deposit(msg.sender, pending, true);
    }

    /// @dev Asienta el rewardDebt sin pagar; usado antes de modificar el deposito.
    function _settlePending(address user) internal pure {
        // no-op logico: el pending se calcula on-the-fly en _pendingOf().
        // Esta funcion existe para futuras extensiones (p.ej. checkpoints).
        user;
    }

    function _pendingOf(address user) internal view returns (uint256) {
        UserInfo storage u = users[user];
        uint256 accumulated = (u.deposit * accRewardPerShare) / ACC_PRECISION;
        if (accumulated <= u.rewardDebt) return 0;
        return accumulated - u.rewardDebt;
    }

    // ============================================================
    // HITOS DE DEPOSITO (logros que pagan un bonus, UNA sola vez cada uno)
    // ============================================================
    // Se basan en el DEPOSITO BRUTO ACUMULADO DE POR VIDA de cada usuario
    // (totalDeposited: incluye depositos normales y los que vienen de compound).
    // El bonus sale de la Dividend Pool -- es decir, del mismo fondo que paga los
    // dividendos diarios a todo el mundo. Si la pool no tiene fondos suficientes
    // en el momento de reclamar, la transaccion revierte (no se puede pagar "a medias").
    // Bitmap en milestonesClaimed: bit0=1 BNB, bit1=10 BNB, bit2=100 BNB, bit3=1000 BNB.

    /// @notice Reclama de golpe todos los bonus de hitos de depósito que ya hayas
    ///         alcanzado y no hubieras reclamado todavia.
    function claimDepositMilestones() external nonReentrant {
        uint256 deposited = users[msg.sender].totalDeposited;
        uint8 claimed = milestonesClaimed[msg.sender];
        uint8 newClaimed = claimed;
        uint256 totalReward;

        if ((claimed & 1) == 0 && deposited >= 1 ether) { newClaimed |= 1; totalReward += 0.001 ether; }
        if ((claimed & 2) == 0 && deposited >= 10 ether) { newClaimed |= 2; totalReward += 0.01 ether; }
        if ((claimed & 4) == 0 && deposited >= 100 ether) { newClaimed |= 4; totalReward += 0.1 ether; }
        if ((claimed & 8) == 0 && deposited >= 1000 ether) { newClaimed |= 8; totalReward += 1 ether; }

        if (totalReward == 0) revert NothingPending();
        if (totalReward > dividendPool) revert NothingPending();

        milestonesClaimed[msg.sender] = newClaimed;
        dividendPool -= totalReward;
        _touchPoolWatermark();

        (bool ok, ) = msg.sender.call{value: totalReward}("");
        if (!ok) revert TransferFailed();

        emit MilestoneClaimed(msg.sender, totalReward);
    }

    // ============================================================
    // DISTRIBUCION DIARIA DE DIVIDENDOS
    // ============================================================

    /// @notice Ejecuta el reparto diario. Cualquiera puede llamarla (keeper-friendly),
    ///         solo tiene efecto si ya paso 1 dia desde el ultimo reparto.
    function distribute() external nonReentrant whenNotPaused {
        if (block.timestamp < lastDistributionAt + SECONDS_PER_DAY) revert RoundNotOver();
        if (totalPrincipal == 0) {
            lastDistributionAt = block.timestamp;
            return;
        }

        _updateSavingsMode();

        uint256 reward = (dividendPool * currentDailyRateBps) / BPS_DENOMINATOR;
        if (reward > dividendPool) reward = dividendPool;

        if (reward > 0) {
            dividendPool -= reward;
            accRewardPerShare += (reward * ACC_PRECISION) / totalPrincipal;
            totalDividendsDistributed += reward;
            _touchPoolWatermark();
        }

        _recordPayout(reward);
        lastDistributionAt = block.timestamp;

        emit Distribution(reward, accRewardPerShare, currentDailyRateBps, savingsModeActive);
    }

    /// @dev Actualiza el maximo y minimo historico de la Dividend Pool. Se llama tras
    ///      cualquier cambio en dividendPool (depositos, retiros, distribute, rifa, subasta).
    function _touchPoolWatermark() internal {
        if (dividendPool > maxDividendPoolEver) {
            maxDividendPoolEver = dividendPool;
        }
        if (minDividendPoolEver == 0 || dividendPool < minDividendPoolEver) {
            minDividendPoolEver = dividendPool;
        }
    }

    function _recordIncome(uint256 amount) internal {
        _dailyIncomeRing[ringCursor] += amount;
        _touchPoolWatermark();
    }

    function _recordPayout(uint256 amount) internal {
        _dailyPayoutRing[ringCursor] += amount;
        ringCursor = (ringCursor + 1) % WINDOW_30_DAYS;
        // al avanzar el cursor, el siguiente slot (el mas antiguo) se resetea para el nuevo dia
        _dailyIncomeRing[ringCursor] = 0;
        _dailyPayoutRing[ringCursor] = 0;
        if (daysRecorded < WINDOW_30_DAYS) daysRecorded += 1;
    }

    function _updateSavingsMode() internal {
        if (daysRecorded < WINDOW_30_DAYS) {
            // aun no hay ventana completa de 30 dias: modo normal
            return;
        }
        uint256 totalIncome;
        uint256 totalPayout;
        for (uint256 i = 0; i < WINDOW_30_DAYS; i++) {
            totalIncome += _dailyIncomeRing[i];
            totalPayout += _dailyPayoutRing[i];
        }

        bool shouldSave = totalIncome < totalPayout;

        if (shouldSave && currentDailyRateBps > DAILY_RATE_MIN_BPS) {
            currentDailyRateBps -= DAILY_RATE_STEP_BPS;
            if (currentDailyRateBps < DAILY_RATE_MIN_BPS) currentDailyRateBps = DAILY_RATE_MIN_BPS;
            if (!savingsModeActive) savingsModeEntries += 1;
            savingsModeActive = true;
            emit ModeChanged(true, currentDailyRateBps);
        } else if (!shouldSave && currentDailyRateBps < DAILY_RATE_MAX_BPS) {
            currentDailyRateBps += DAILY_RATE_STEP_BPS;
            if (currentDailyRateBps > DAILY_RATE_MAX_BPS) currentDailyRateBps = DAILY_RATE_MAX_BPS;
            if (currentDailyRateBps == DAILY_RATE_MAX_BPS) savingsModeActive = false;
            emit ModeChanged(savingsModeActive, currentDailyRateBps);
        }
    }

    // ============================================================
    // RIFA DIARIA - 10 PREMIOS
    // ============================================================

    function buyRaffleTickets(uint256 numTickets) external payable nonReentrant whenNotPaused {
        if (numTickets == 0) revert ZeroAmount();
        if (raffleRoundClosed) revert RoundAlreadyClosed();
        if (block.timestamp >= raffleRoundStart + SECONDS_PER_DAY) revert RoundExpired();
        if (msg.value != ticketPrice * numTickets) revert ZeroAmount();
        if (_raffleEntries.length + numTickets > MAX_RAFFLE_ENTRIES) revert NoParticipants();

        uint256 toPot = (msg.value * DEPOSIT_TO_PRINCIPAL_BPS) / BPS_DENOMINATOR; // 90%
        uint256 toPool = (msg.value * DEPOSIT_TO_POOL_BPS) / BPS_DENOMINATOR;     // 7%
        uint256 toCreator = msg.value - toPot - toPool;                          // 3%

        raffleRoundPot += toPot;
        dividendPool += toPool;
        totalCreatorEarnings += toCreator;
        _recordIncome(toPool);

        raffleTicketsOf[raffleRoundId][msg.sender] += numTickets;
        lifetimeActivity[msg.sender].raffleTickets += numTickets;
        _addXP(msg.sender, numTickets * XP_PER_RAFFLE_TICKET);
        for (uint256 i = 0; i < numTickets; i++) {
            _raffleEntries.push(msg.sender);
        }

        if (toCreator > 0) {
            (bool ok, ) = creatorWallet.call{value: toCreator}("");
            if (!ok) revert TransferFailed();
        }

        emit RaffleTicketBought(raffleRoundId, msg.sender, numTickets, toPot);
    }

    /// @notice Cierra la ronda de rifa (requiere que haya pasado >=24h) y selecciona
    ///         hasta 10 ganadores unicos, ponderados por numero de tickets.
    /// @dev Aleatoriedad basada en blockhash: ver aviso de seguridad en cabecera del contrato.
    function closeRaffleRound() external nonReentrant whenNotPaused {
        if (block.timestamp < raffleRoundStart + SECONDS_PER_DAY) revert RoundNotOver();
        if (raffleRoundClosed) revert RoundAlreadyClosed();

        uint256 entryCount = _raffleEntries.length;
        address[10] memory winners;
        uint256[10] memory prizes;

        if (entryCount > 0) {
            uint256 winnersToPick = entryCount < 10 ? entryCount : 10;
            bool[] memory pickedEntry = new bool[](entryCount);
            // Se combinan varios blockhashes recientes (no solo el anterior) para que
            // manipular el resultado exija controlar varios bloques consecutivos en vez
            // de uno solo. Sigue siendo pseudoaleatoriedad on-chain, no un oraculo
            // verificable como Chainlink VRF -- ver aviso de seguridad en la cabecera.
            uint256 seed = uint256(keccak256(abi.encodePacked(
                blockhash(block.number - 1),
                blockhash(block.number - 2),
                blockhash(block.number - 3),
                block.timestamp,
                raffleRoundId
            )));

            for (uint256 w = 0; w < winnersToPick; w++) {
                uint256 idx;
                uint256 attempts;
                do {
                    seed = uint256(keccak256(abi.encodePacked(seed, w, attempts)));
                    idx = seed % entryCount;
                    attempts++;
                } while (pickedEntry[idx] && attempts < entryCount * 2);

                // fallback lineal si las colisiones se agotan (garantiza terminacion)
                if (pickedEntry[idx]) {
                    for (uint256 s = 0; s < entryCount; s++) {
                        if (!pickedEntry[s]) { idx = s; break; }
                    }
                }

                pickedEntry[idx] = true;
                address winner = _raffleEntries[idx];
                winners[w] = winner;
                uint256 prize = (raffleRoundPot * PRIZE_SPLIT_BPS[w]) / BPS_DENOMINATOR;
                prizes[w] = prize;
                raffleClaimable[raffleRoundId][winner] += prize;
                raffleWonAmount[raffleRoundId][winner] += prize;
                _raffleWinnersByRound[raffleRoundId].push(winner);
            }
        }

        raffleRoundClosed = true;
        emit RaffleRoundClosed(raffleRoundId, raffleRoundPot, winners, prizes);

        // preparar siguiente ronda
        raffleRoundId += 1;
        raffleRoundStart = block.timestamp;
        raffleRoundPot = 0;
        raffleRoundClosed = false;
        delete _raffleEntries;
    }

    function claimRafflePrize(uint256 roundId) external nonReentrant {
        uint256 amount = raffleClaimable[roundId][msg.sender];
        if (amount == 0) revert NothingPending();
        raffleClaimable[roundId][msg.sender] = 0;

        (bool ok, ) = msg.sender.call{value: amount}("");
        if (!ok) revert TransferFailed();

        emit RafflePrizeClaimed(roundId, msg.sender, amount);
    }

    // ============================================================
    // SUBASTA DE CUENTA ATRAS - REPARTO ENTRE ULTIMOS 10 PARTICIPANTES
    // ============================================================

    function placeBid() external payable nonReentrant whenNotPaused {
        if (auctionRoundClosed) revert AuctionOver();
        if (block.timestamp >= auctionDeadline) revert AuctionOver();

        uint256 requiredBid = auctionCurrentBid == 0 ? AUCTION_START_BID : auctionCurrentBid + AUCTION_BID_STEP;
        if (msg.value != requiredBid) revert BidTooLow();

        uint256 toPot = (msg.value * DEPOSIT_TO_PRINCIPAL_BPS) / BPS_DENOMINATOR; // 90%
        uint256 toPool = (msg.value * DEPOSIT_TO_POOL_BPS) / BPS_DENOMINATOR;     // 7%
        uint256 toCreator = msg.value - toPot - toPool;                          // 3%

        auctionPot += toPot;
        dividendPool += toPool;
        totalCreatorEarnings += toCreator;
        _recordIncome(toPool);

        auctionCurrentBid = msg.value;
        auctionCurrentLeader = msg.sender;
        auctionDeadline += AUCTION_EXTENSION;

        _pushLastBidder(msg.sender);
        lifetimeActivity[msg.sender].auctionBids += 1;
        _addXP(msg.sender, XP_PER_AUCTION_BID);

        if (toCreator > 0) {
            (bool ok, ) = creatorWallet.call{value: toCreator}("");
            if (!ok) revert TransferFailed();
        }

        emit AuctionBid(auctionRoundId, msg.sender, msg.value, auctionDeadline);
    }

    /// @dev Mantiene una cola de los ultimos 10 bidders unicos en orden cronologico inverso.
    function _pushLastBidder(address bidder) internal {
        // elimina apariciones previas de este bidder para no duplicar su puesto
        uint256 len = _auctionLastBidders.length;
        for (uint256 i = 0; i < len; i++) {
            if (_auctionLastBidders[i] == bidder) {
                _auctionLastBidders[i] = _auctionLastBidders[len - 1];
                _auctionLastBidders.pop();
                break;
            }
        }
        _auctionLastBidders.push(bidder);
        if (_auctionLastBidders.length > 10) {
            // quitar el mas antiguo (posicion 0), desplazando el array
            for (uint256 i = 0; i < _auctionLastBidders.length - 1; i++) {
                _auctionLastBidders[i] = _auctionLastBidders[i + 1];
            }
            _auctionLastBidders.pop();
        }
    }

    function closeAuctionRound() external nonReentrant whenNotPaused {
        if (block.timestamp < auctionDeadline) revert AuctionNotOver();
        if (auctionRoundClosed) revert RoundAlreadyClosed();

        uint256 n = _auctionLastBidders.length;
        address[] memory lastBidders = new address[](n);
        uint256[] memory prizes = new uint256[](n);

        // _auctionLastBidders[n-1] es el ULTIMO en pujar (el que gano la cuenta atras),
        // por tanto recibe el primer puesto del reparto (indice 0 de PRIZE_SPLIT_BPS)
        for (uint256 i = 0; i < n; i++) {
            address bidder = _auctionLastBidders[n - 1 - i];
            uint256 prize = (auctionPot * PRIZE_SPLIT_BPS[i]) / BPS_DENOMINATOR;
            lastBidders[i] = bidder;
            prizes[i] = prize;
            auctionClaimable[auctionRoundId][bidder] += prize;
            auctionWonAmount[auctionRoundId][bidder] += prize;
            _auctionWinnersByRound[auctionRoundId].push(bidder);
        }

        auctionRoundClosed = true;
        emit AuctionRoundClosed(auctionRoundId, auctionPot, lastBidders, prizes);

        // preparar siguiente ronda
        auctionRoundId += 1;
        auctionPot = 0;
        auctionCurrentBid = 0;
        auctionCurrentLeader = address(0);
        auctionDeadline = block.timestamp + AUCTION_INITIAL_DURATION;
        auctionRoundClosed = false;
        delete _auctionLastBidders;
    }

    function claimAuctionPrize(uint256 roundId) external nonReentrant {
        uint256 amount = auctionClaimable[roundId][msg.sender];
        if (amount == 0) revert NothingPending();
        auctionClaimable[roundId][msg.sender] = 0;

        (bool ok, ) = msg.sender.call{value: amount}("");
        if (!ok) revert TransferFailed();

        emit AuctionPrizeClaimed(roundId, msg.sender, amount);
    }

    // ============================================================
    // JEFE MUNDIAL (IDLE RPG AFK)
    // ============================================================
    // Cada temporada dura 7 dias. El daño se acumula pasivamente segun
    // Poder x tiempo activo (igual de "idle" que el propio banco: no hace
    // falta ninguna transaccion de "atacar"). Al pagar la entrada empiezas
    // con el mismo heroe base; el equipo (4 slots) se compra con BNB con el
    // mismo reparto 90% Prize Pool / 7% Dividend Pool / 3% creador. Al
    // terminar la temporada, el Prize Pool se reparte proporcionalmente al
    // % de daño de cada jugador sobre el daño total - sin ranking, sin
    // necesidad de ordenar a nadie.

    /// @dev Asienta el daño acumulado de un jugador hasta ahora (o hasta el
    ///      fin de temporada si ya paso). Debe llamarse ANTES de cambiar su
    ///      poder, para que el daño pasado se calcule con el poder antiguo.
    function _settleBossDamage(uint256 seasonId, address player, uint256 seasonEnd) internal {
        BossPlayer storage p = bossPlayers[seasonId][player];
        uint256 cap = block.timestamp < seasonEnd ? block.timestamp : seasonEnd;
        if (cap > p.lastCheckpoint && p.power > 0) {
            uint256 newDamage = p.power * (cap - p.lastCheckpoint);
            p.totalDamage += newDamage;
            bossSeasonTotalDamage += newDamage;
            _addXP(player, newDamage * XP_PER_BOSS_DAMAGE_UNIT);
            // boardId = seasonId (siempre >=1, nunca colisiona con XP_BOARD_ID=0)
            _updateBoard(seasonId, player, p.totalDamage);
        }
        if (cap > p.lastCheckpoint) {
            p.lastCheckpoint = cap;
        }
    }

    /// @notice Leaderboard de daño de una temporada, con el daño ASENTADO (settledDamage,
    ///         no en vivo) para cada jugador guardado. Para ver el daño en vivo exacto
    ///         de un jugador concreto, usar getBossPlayerInfo(seasonId, direccion).
    function getBossLeaderboard(uint256 seasonId) external view returns (address[] memory addrs, uint256[] memory damages) {
        return _readBoard(seasonId);
    }

    function joinBossSeason() external payable nonReentrant whenNotPaused {
        if (block.timestamp >= bossSeasonEnd) revert SeasonOver();
        if (msg.value != bossEntryFee) revert WrongEntryFee();

        uint256 seasonId = bossSeasonId;
        BossPlayer storage p = bossPlayers[seasonId][msg.sender];
        if (p.joined) revert AlreadyJoined();
        if (_bossParticipants[seasonId].length >= MAX_BOSS_PLAYERS) revert TooManyPlayers();

        uint256 toPool = (msg.value * DEPOSIT_TO_PRINCIPAL_BPS) / BPS_DENOMINATOR; // 90% al Prize Pool
        uint256 toDividend = (msg.value * DEPOSIT_TO_POOL_BPS) / BPS_DENOMINATOR;  // 7%
        uint256 toCreator = msg.value - toPool - toDividend;                       // 3%

        p.joined = true;
        p.power = BASE_HERO_POWER;
        p.lastCheckpoint = block.timestamp;
        lifetimeActivity[msg.sender].bossSeasonsJoined += 1;

        _bossParticipants[seasonId].push(msg.sender);
        bossPrizePool += toPool;
        dividendPool += toDividend;
        totalCreatorEarnings += toCreator;
        _recordIncome(toDividend);

        if (toCreator > 0) {
            (bool ok, ) = creatorWallet.call{value: toCreator}("");
            if (!ok) revert TransferFailed();
        }

        emit BossSeasonJoined(seasonId, msg.sender, p.power);
    }

    function upgradeBossEquipment(uint256 slot) external payable nonReentrant whenNotPaused {
        if (slot >= EQUIP_SLOT_COUNT) revert InvalidSlot();
        if (block.timestamp >= bossSeasonEnd) revert SeasonOver();

        uint256 seasonId = bossSeasonId;
        BossPlayer storage p = bossPlayers[seasonId][msg.sender];
        if (!p.joined) revert NotJoined();

        uint256 currentLevel = bossEquipmentLevel[seasonId][msg.sender][slot];
        if (currentLevel >= MAX_EQUIPMENT_LEVEL) revert MaxEquipmentLevel();

        uint256 cost = EQUIPMENT_BASE_COST * (currentLevel + 1);
        if (msg.value != cost) revert WrongEntryFee();

        // asentar el daño pasado ANTES de subir el poder
        _settleBossDamage(seasonId, msg.sender, bossSeasonEnd);

        bossEquipmentLevel[seasonId][msg.sender][slot] = currentLevel + 1;
        p.power += EQUIPMENT_POWER_PER_LEVEL;

        uint256 toPool = (msg.value * DEPOSIT_TO_PRINCIPAL_BPS) / BPS_DENOMINATOR;
        uint256 toDividend = (msg.value * DEPOSIT_TO_POOL_BPS) / BPS_DENOMINATOR;
        uint256 toCreator = msg.value - toPool - toDividend;

        bossPrizePool += toPool;
        dividendPool += toDividend;
        totalCreatorEarnings += toCreator;
        _recordIncome(toDividend);

        if (toCreator > 0) {
            (bool ok, ) = creatorWallet.call{value: toCreator}("");
            if (!ok) revert TransferFailed();
        }

        emit BossEquipmentUpgraded(seasonId, msg.sender, slot, currentLevel + 1, p.power, cost);
    }

    /// @notice Asienta el daño de hasta `count` jugadores sin asentar de la temporada
    ///         actual (solo funciona una vez terminada). Cualquiera puede llamarla
    ///         (keeper-friendly), en tantas llamadas como haga falta para cubrir a
    ///         todos los jugadores sin recorrerlos todos en una sola transaccion.
    function settleBossBatch(uint256 count) external nonReentrant {
        uint256 seasonId = bossSeasonId;
        if (block.timestamp < bossSeasonEnd) revert SeasonNotOver();
        if (bossSeasonFinalizedByRound[seasonId]) revert AlreadyClaimed();

        address[] storage participants = _bossParticipants[seasonId];
        uint256 total = participants.length;
        uint256 endIdx = bossSettleCursor + count;
        if (endIdx > total) endIdx = total;

        for (uint256 i = bossSettleCursor; i < endIdx; i++) {
            _settleBossDamage(seasonId, participants[i], bossSeasonEnd);
        }
        bossSettleCursor = endIdx;

        if (bossSettleCursor >= total) {
            bossSeasonFinalizedByRound[seasonId] = true;
            bossSeasonPrizePoolFinal[seasonId] = bossPrizePool;
            bossSeasonTotalDamageFinal[seasonId] = bossSeasonTotalDamage;
            emit BossSeasonFinalized(seasonId, bossPrizePool, bossSeasonTotalDamage);

            // preparar siguiente temporada
            bossSeasonId += 1;
            bossSeasonStart = block.timestamp;
            bossSeasonEnd = block.timestamp + SEASON_DURATION;
            bossPrizePool = 0;
            bossSeasonTotalDamage = 0;
            bossSettleCursor = 0;
        }
    }

    function claimBossPrize(uint256 seasonId) external nonReentrant {
        if (!bossSeasonFinalizedByRound[seasonId]) revert SeasonNotFinalized();
        if (bossPrizeClaimed[seasonId][msg.sender]) revert AlreadyClaimed();

        BossPlayer storage p = bossPlayers[seasonId][msg.sender];
        if (!p.joined) revert NotJoined();

        uint256 totalDamage = bossSeasonTotalDamageFinal[seasonId];
        if (totalDamage == 0) revert NothingPending();

        uint256 prize = (p.totalDamage * bossSeasonPrizePoolFinal[seasonId]) / totalDamage;
        if (prize == 0) revert NothingPending();

        bossPrizeClaimed[seasonId][msg.sender] = true;

        (bool ok, ) = msg.sender.call{value: prize}("");
        if (!ok) revert TransferFailed();

        emit BossPrizeClaimed(seasonId, msg.sender, prize);
    }

    /// @notice Info en vivo de la temporada actual del Jefe Mundial.
    function getBossSeasonInfo() external view returns (
        uint256 seasonId,
        uint256 seasonStart,
        uint256 seasonEnd,
        uint256 prizePool,
        uint256 participantsCount,
        uint256 timeRemaining,
        bool settling,
        uint256 settleCursor
    ) {
        uint256 remaining = block.timestamp >= bossSeasonEnd ? 0 : bossSeasonEnd - block.timestamp;
        return (
            bossSeasonId,
            bossSeasonStart,
            bossSeasonEnd,
            bossPrizePool,
            _bossParticipants[bossSeasonId].length,
            remaining,
            block.timestamp >= bossSeasonEnd && !bossSeasonFinalizedByRound[bossSeasonId],
            bossSettleCursor
        );
    }

    /// @notice Datos del jugador para una temporada dada, incluyendo el daño
    ///         estimado en vivo (asentado hasta el instante actual o el fin de
    ///         temporada, lo que ocurra antes).
    struct BossPlayerView {
        uint256 power;
        uint256 liveDamage;
        uint256 settledDamage;
        uint256[4] equipLevels;
        bool joined;
        bool claimed;
    }

    function getBossPlayerInfo(uint256 seasonId, address player) external view returns (BossPlayerView memory info) {
        BossPlayer storage p = bossPlayers[seasonId][player];
        uint256 pending = 0;
        if (!bossSeasonFinalizedByRound[seasonId] && seasonId == bossSeasonId) {
            uint256 cap = block.timestamp < bossSeasonEnd ? block.timestamp : bossSeasonEnd;
            if (cap > p.lastCheckpoint && p.power > 0) {
                pending = p.power * (cap - p.lastCheckpoint);
            }
        }
        info.power = p.power;
        info.liveDamage = p.totalDamage + pending;
        info.settledDamage = p.totalDamage;
        for (uint256 i = 0; i < EQUIP_SLOT_COUNT; i++) {
            info.equipLevels[i] = bossEquipmentLevel[seasonId][player][i];
        }
        info.joined = p.joined;
        info.claimed = bossPrizeClaimed[seasonId][player];
    }

    // ============================================================
    // ESTADISTICAS PUBLICAS - PROTOCOLO
    // ============================================================

    struct ProtocolStats {
        uint256 tvl;
        uint256 dividendPoolBalance;
        uint256 usersCount;
        uint256 dailyRateBps;
        uint256 dailyRewardEstimate;
        uint256 creatorEarnings;
        uint256 totalDistributed;
        uint256 totalDepositsCount_;
        uint256 totalWithdrawalsCount_;
        uint256 totalClaimsCount_;
        uint256 totalCompoundsCount_;
        bool savingsMode;
        uint256 maxPoolEver;
        uint256 minPoolEver;
        uint256 largestDeposit_;
        uint256 largestClaim_;
        uint256 largestCompound_;
        uint256 savingsModeEntries_;
    }

    function getProtocolStats() external view returns (ProtocolStats memory) {
        return ProtocolStats({
            tvl: totalPrincipal,
            dividendPoolBalance: dividendPool,
            usersCount: totalUsers,
            dailyRateBps: currentDailyRateBps,
            dailyRewardEstimate: (dividendPool * currentDailyRateBps) / BPS_DENOMINATOR,
            creatorEarnings: totalCreatorEarnings,
            totalDistributed: totalDividendsDistributed,
            totalDepositsCount_: totalDepositsCount,
            totalWithdrawalsCount_: totalWithdrawalsCount,
            totalClaimsCount_: totalClaimsCount,
            totalCompoundsCount_: totalCompoundsCount,
            savingsMode: savingsModeActive,
            maxPoolEver: maxDividendPoolEver,
            minPoolEver: minDividendPoolEver,
            largestDeposit_: largestDeposit,
            largestClaim_: largestClaim,
            largestCompound_: largestCompound,
            savingsModeEntries_: savingsModeEntries
        });
    }

    /// @notice Suma de comisiones entradas al Dividend Pool y de dividendos repartidos
    ///         en los ultimos `n` dias YA CERRADOS (no incluye el dia en curso, que
    ///         todavia se esta acumulando). `n` se acota automaticamente a los dias
    ///         de los que hay registro (maximo 30).
    function getIncomeStats(uint256 n) external view returns (uint256 income, uint256 payout) {
        uint256 count = n < daysRecorded ? n : daysRecorded;
        uint256 idx = ringCursor;
        for (uint256 i = 0; i < count; i++) {
            idx = idx == 0 ? WINDOW_30_DAYS - 1 : idx - 1;
            income += _dailyIncomeRing[idx];
            payout += _dailyPayoutRing[idx];
        }
    }

    struct UserStats {
        uint256 depositAmount;
        uint256 shareBps;          // participacion sobre TVL, en basis points
        uint256 pending;
        uint256 lifetimeClaimed;
        uint256 totalDeposited;
        uint256 totalWithdrawn;
        uint256 totalCompounded;
        int256 roiBps;             // ROI en basis points, puede ser negativo
        uint256 feesRecoveredBps;  // % de comision inicial recuperada via dividendos, en bps
    }

    function getUserStats(address user) external view returns (UserStats memory) {
        UserInfo storage u = users[user];
        uint256 share = totalPrincipal == 0 ? 0 : (u.deposit * BPS_DENOMINATOR) / totalPrincipal;
        uint256 pending = _pendingOf(user);

        uint256 totalReturned = u.totalWithdrawn + u.lifetimeClaimed + u.deposit;

        int256 roi = 0;
        if (u.totalDeposited > 0) {
            roi = (int256(totalReturned) - int256(u.totalDeposited)) * int256(uint256(BPS_DENOMINATOR)) / int256(u.totalDeposited);
        }

        uint256 feesPaid = u.totalDeposited == 0 ? 0 :
            (u.totalDeposited * (DEPOSIT_TO_POOL_BPS + DEPOSIT_TO_CREATOR_BPS)) / BPS_DENOMINATOR;
        uint256 feesRecovered = feesPaid == 0 ? 0 :
            ((u.lifetimeClaimed + pending) * BPS_DENOMINATOR) / feesPaid;
        if (feesRecovered > BPS_DENOMINATOR) feesRecovered = BPS_DENOMINATOR; // cap a 100% para el display

        return UserStats({
            depositAmount: u.deposit,
            shareBps: share,
            pending: pending,
            lifetimeClaimed: u.lifetimeClaimed,
            totalDeposited: u.totalDeposited,
            totalWithdrawn: u.totalWithdrawn,
            totalCompounded: u.totalCompounded,
            roiBps: roi,
            feesRecoveredBps: feesRecovered
        });
    }

    function getRaffleInfo() external view returns (
        uint256 roundId,
        uint256 roundStart,
        uint256 pot,
        uint256 entriesCount,
        uint256 timeRemaining
    ) {
        uint256 elapsed = block.timestamp - raffleRoundStart;
        uint256 remaining = elapsed >= SECONDS_PER_DAY ? 0 : SECONDS_PER_DAY - elapsed;
        return (raffleRoundId, raffleRoundStart, raffleRoundPot, _raffleEntries.length, remaining);
    }

    function getAuctionInfo() external view returns (
        uint256 roundId,
        uint256 pot,
        uint256 currentBid,
        address leader,
        uint256 deadline,
        uint256 nextBidRequired
    ) {
        uint256 next = auctionCurrentBid == 0 ? AUCTION_START_BID : auctionCurrentBid + AUCTION_BID_STEP;
        return (auctionRoundId, auctionPot, auctionCurrentBid, auctionCurrentLeader, auctionDeadline, next);
    }

    /// @notice Ranking en vivo de la subasta en curso: posicion 0 = ultimo postor (ganaria
    ///         el primer premio si se cerrara ahora), hasta 10 posiciones.
    function getAuctionRanking() external view returns (address[] memory ranking) {
        uint256 n = _auctionLastBidders.length;
        ranking = new address[](n);
        for (uint256 i = 0; i < n; i++) {
            ranking[i] = _auctionLastBidders[n - 1 - i];
        }
    }

    /// @notice Ganadores de una ronda de subasta ya cerrada, en orden de premio (indice 0 = mayor premio).
    function getAuctionWinners(uint256 roundId) external view returns (address[] memory) {
        return _auctionWinnersByRound[roundId];
    }

    /// @notice Ganadores de una ronda de rifa ya cerrada, en orden de premio (indice 0 = mayor premio).
    function getRaffleWinners(uint256 roundId) external view returns (address[] memory) {
        return _raffleWinnersByRound[roundId];
    }

    // ============================================================
    // ADMIN - SOLO PAUSA/REANUDACION (ninguna regla economica es modificable)
    // ============================================================

    function pause() external onlyOwner {
        _pause();
    }

    function unpause() external onlyOwner {
        _unpause();
    }

    // ============================================================
    // RECEPCION DIRECTA DE BNB - se trata como deposito normal
    // ============================================================
    receive() external payable {
        if (msg.value < MIN_DEPOSIT_AMOUNT) revert BelowMinimumDeposit();
        _deposit(msg.sender, msg.value, false);
    }
}
