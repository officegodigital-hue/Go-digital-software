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
  port: 3306,
  user: process.env.DB_USER || 'root',
  password: process.env.DB_PASSWORD || '',
  database: process.env.DB_NAME || 'godigital_db',

  waitForConnections: true,
  connectionLimit: 25,
  queueLimit: 0,
  enableKeepAlive: true,
  keepAliveInitialDelay: 30000,
});

// Best-effort: raise the server's max_allowed_packet so large report payloads
// are accepted. Needs SUPER / SYSTEM_VARIABLES_ADMIN (root@localhost has it).
// Only affects connections opened afterwards, which covers report submissions.
// The durable fix is `max_allowed_packet=256M` in my.cnf + a MySQL restart.
pool.query('SET GLOBAL max_allowed_packet = 268435456')
  .then(() => console.log('✅ max_allowed_packet raised for report payloads'))
  .catch(err =>
    console.warn('⚠️ Could not raise max_allowed_packet (set it in my.cnf):', err.message));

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
async function checkDatabaseConnection() {
  const connection = await pool.getConnection();
  try {
    await connection.ping();
  } finally {
    connection.release();
  }
}

pool.checkDatabaseConnection = checkDatabaseConnection;

module.exports = pool;
