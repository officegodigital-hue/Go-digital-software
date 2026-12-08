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

const pool = mysql.createPool({
  host: process.env.DB_HOST || 'localhost',
  port: Number(process.env.DB_PORT || 3306),
  user: process.env.DB_USER || 'root',
  password: process.env.DB_PASSWORD || '',
  database: process.env.DB_NAME || 'godigital_db',

  waitForConnections: true,
  connectionLimit: 25,
  queueLimit: 0,
  enableKeepAlive: true,
  keepAliveInitialDelay: 30000,
  connectTimeout: Number(process.env.DB_CONNECT_TIMEOUT || 30000),
});

// Best-effort: raise the server's max_allowed_packet so large report payloads
// are accepted. Needs SUPER / SYSTEM_VARIABLES_ADMIN (root@localhost has it).
// Only affects connections opened afterwards, which covers report submissions.
// The durable fix is `max_allowed_packet=256M` in my.cnf + a MySQL restart.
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
  .then(connection => {
    console.log('✅ Database pool created successfully');
    connection.release();
  })
  .catch(err => {
    console.error('❌ Database pool error:', err.message);
  });

// Keep a small explicit health check for startup jobs. The exported MySQL
// promise pool does not provide this helper itself, but server.js uses it
// before starting reconciliation work.
module.exports = pool;
module.exports.checkDatabaseConnection = checkDatabaseConnection;
