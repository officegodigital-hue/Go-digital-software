// const mysql = require('mysql2');
// require('dotenv').config();

// const pool = mysql.createPool({
//   host: process.env.DB_HOST || 'localhost',
//   user: process.env.DB_USER || 'root',
//   password: process.env.DB_PASSWORD || '',
//   database: process.env.DB_NAME || 'godigital_db',
//   waitForConnections: true,
//   connectionLimit: 10
// });

// module.exports = pool.promise();

// const mysql = require('mysql2/promise');

// const pool = mysql.createPool({
//   host:               'localhost',
//   port:               3306,
//   user:               'root',
//   password:           '',       
//   database:           'godigital_db',
//   waitForConnections: true,
//   connectionLimit:    10,
//   queueLimit:         0,
// });

// module.exports = pool;

// const mysql = require('mysql2');
// require('dotenv').config();

// const pool = mysql.createPool({
//   host: process.env.DB_HOST || 'localhost',
//   user: process.env.DB_USER || 'root',
//   password: process.env.DB_PASSWORD || '',
//   database: process.env.DB_NAME || 'godigital_db',
//   waitForConnections: true,
//   connectionLimit: 10
// });

// module.exports = pool.promise();

const mysql = require('mysql2/promise');
require('dotenv').config();
const fs = require('fs');

// An explicitly configured CA enables certificate and hostname verification.
// Leave existing local database connections unchanged when no CA is supplied.
const sslCaPath = process.env.DB_SSL_CA_PATH;
const ssl = sslCaPath
  ? { ca: fs.readFileSync(sslCaPath, 'utf8'), rejectUnauthorized: true, verifyIdentity: true }
  : undefined;

const pool = mysql.createPool({
  host: process.env.DB_HOST || 'localhost',
  port: Number(process.env.DB_PORT || 3306),
  user: process.env.DB_USER || 'root',
  password: process.env.DB_PASSWORD || '',
  database: process.env.DB_NAME || 'godigital_db',
  ...(ssl ? { ssl } : {}),

  waitForConnections: true,
  connectionLimit: 25,
  queueLimit: 0,
  enableKeepAlive: true,
  keepAliveInitialDelay: 30000,
  connectTimeout: Number(process.env.DB_CONNECT_TIMEOUT || 30000),
});

// Report drafts keep screenshots and poster images with their report data.
// A default MariaDB packet is commonly only 16 MB, which can disconnect a
// save after several perfectly valid dashboard images are selected. Raise the
// server default at startup when this local DB account permits it. There is no
// UI image-size ceiling; this only removes an infrastructure bottleneck.
const requestedPacketBytes = Math.min(
  Math.max(Number(process.env.REPORT_DB_PACKET_BYTES || 256 * 1024 * 1024), 16 * 1024 * 1024),
  1024 * 1024 * 1024,
);

async function configureReportPacket(connection) {
  if (process.env.GD_STAGING === '1') return false;
  try {
    const [rows] = await connection.query("SHOW GLOBAL VARIABLES LIKE 'max_allowed_packet'");
    const current = Number(rows[0]?.Value || rows[0]?.value || 0);
    if (current >= requestedPacketBytes) return false;
    // [requestedPacketBytes] is an application-controlled finite number,
    // clamped above before interpolation.
    await connection.query(`SET GLOBAL max_allowed_packet = ${requestedPacketBytes}`);
    console.log(`✅ Database max_allowed_packet raised to ${requestedPacketBytes} bytes for report images`);
    return true;
  } catch (error) {
    // Hosted DB users may not have SYSTEM_VARIABLES_ADMIN. Normal database
    // work still continues and the server logs the durable configuration hint.
    console.warn(`Report image packet configuration skipped: ${error.message}`);
    return false;
  }
}

let startupCheck = null;
async function checkDatabaseConnection({ attempts = 5, delayMs = 2000 } = {}) {
  if (startupCheck) return startupCheck;
  startupCheck = (async () => {
    let lastError;
    for (let attempt = 1; attempt <= attempts; attempt += 1) {
      try {
        const connection = await pool.getConnection();
        try {
          await connection.query('SELECT 1');
          if (attempt > 1) console.log(`✅ Database connection ready after retry ${attempt - 1}`);
          return true;
        } finally {
          connection.release();
        }
      } catch (error) {
        lastError = error;
        console.error(`Database connection attempt ${attempt}/${attempts} failed: ${error.message}`);
        if (attempt < attempts) await new Promise((resolve) => setTimeout(resolve, delayMs));
      }
    }
    startupCheck = null;
    throw lastError;
  })();
  return startupCheck;
}

pool.getConnection()
  .then(async connection => {
    console.log('✅ Database pool created successfully');
    const packetChanged = await configureReportPacket(connection);
    // max_allowed_packet is copied into a MySQL session at connect time. Drop
    // the one startup connection after a global change so the pool creates a
    // fresh session using the enlarged value for report saves.
    if (packetChanged) connection.destroy();
    else connection.release();
  })
  .catch(err => {
    console.error('❌ Database pool error:', err.message);
  });

// Keep a small explicit health check for startup jobs. The exported MySQL
// promise pool does not provide this helper itself, but server.js uses it
// before starting reconciliation work.
module.exports = pool;
module.exports.checkDatabaseConnection = checkDatabaseConnection;
