const express = require('express');
const router = express.Router();
var moment = require('moment');
var requestIp = require('request-ip');
const logger = require('../logger');
const userController = require('../controllers/userController');
const adminController = require('../controllers/adminController');
const dataController = require('../controllers/dataController');

router.post('/api/authenticate', function (req, res, next) {
  let email = req.body.email;
  let password = req.body.password;
  userController.authenticate(email, password)
    .then(data => {
      logger.trace();
      db.user.logAction(data.user_id, 'register');
      res.status(200);
      let token = getToken(data.user_id);
      res.json({
        success: true,
        message: 'Authentication successful. Use this token for other requests',
        token: token
      });
    })
    .catch(err => {
      logger.trace();
      res.status(401);
      res.json({
        status : false,
        message : err.error
      });
    });
});

router.post('/api/verify-endpoint', function (req, res, next) {
  let code = req.headers['x-access-token'];
  let endpointId = req.body.id;
  let IP = requestIp.getClientIp(req);
  userController.verifyEndpoint(endpointId, IP, code)
  .then(data => {
    if(data) {
      logger.trace();
      res.status(200);
      res.json({
        status : true,
        message : 'EndPoint Successfully Verified.'
      });
    } else {
      logger.trace();
      res.status(422);
      res.json({
        status : false,
        message : 'Invalid Arguments'
      });
    }
  })
  .catch(err => {
    logger.trace();
    if(err.extra.name=="QueryResultError") {
      res.status(422);
      res.json({
        status : false,
        message : 'Invalid Arguments'
      });
    }  else {
      res.status(500);
      res.json({
        status : false,
        message : 'Unknown Error'
      });
    }
  })

});

// logged admin user !!!
router.use('/api/data', function (req, res, next) {
  let user = req.session.user;
  if (!user) {
    logger.trace();
    res.status(401);
    res.send({
        status : false,
        error : 'Unauthorized Request.'
      });
  }
  next()
});

router.param('filterUser',function (req, res, next, user){
  //TODO 'all' or 'userid'
  next();
})

router.param('serviceId',function (req, res, next, serviceId){
  const value = Number(serviceId);
  if(serviceId != 'all' && (isNaN(value) || value === Infinity || String(Math.floor(value)) !== serviceId || value < 0)){
    throw new Error('Invalid Service id.');
  }
  next();
})

router.param('period',function (req, res, next, period){
  if(period.indexOf('--') != -1) throw new Error('Invalid period format.');
  const dateParts = period.split('-');
  if(dateParts.length  >  3) throw new Error('Invalid period format.');
  const date = [...dateParts,'01','01'].slice(0,3).join('-');
  if(! moment(date, 'YYYY-MM-DD',true).isValid()) throw new Error('Invalid period format.');
  const periods = ["year", "month", "day", "hour"];
  req.params.interval = periods[dateParts.length];
  req.params.duration = periods[dateParts.length - 1];
  req.params.date = date;
  req.params.datePath = dateParts;
  next();
})

router.get('/api/data/user/:filterUser/:serviceId/:period', function (req, res, next) {
  logger.trace();
  let user = req.session.user;
  if (req.params.filterUser != user.user_id && !user.is_admin) {
      res.status(403);
      res.send({
        status : false,
        error : 'Permission Denied.'
      });
  } else {
    if (req.params.serviceId != 'all') {
      service = dataController.getService(req.params.serviceId);
    } else {
      service = {name: 'all', service_id: 'all'};
    }
    Promise.all([service]).then(values => {
      dataController.getPeriodCounts(
          req.params.date,
          req.params.duration,
          req.params.interval,
          req.params.datePath,
          {
            ...(
               req.params.filterUser != 'all'
               ? {user_id: req.params.filterUser}
               : {}
               ),
            ...(
               req.params.serviceId != 'all'
               ? {service_id: req.params.serviceId}
               : {}
               )
          }
        ).then( data => {
          res.json({data: data, metadata: {service_name: values[0].name, service_id: values[0].service_id  }});
        }).catch();
    });
  }
});

router.param('ip',function (req, res, next, ip){
  //TODO validate ip !!!
  next();
})

router.get('/api/data/ip/:ip/:serviceId/:period', function (req, res, next) {
  logger.trace();
  let user = req.session.user;
  if (!user.is_admin) {
      res.status(403);
      res.send({
        status : false,
        error : 'Permission Denied.'
      });
  } else {
    if (req.params.serviceId != 'all') {
      service = dataController.getService(req.params.serviceId);
    } else {
      service = {name: 'all', service_id: 'all'};
    }
    Promise.all([service]).then(values => {
        dataController.getPeriodCounts(
          req.params.date,
          req.params.duration,
          req.params.interval,
          req.params.datePath,
          {
            ip: req.params.ip,
            ...(
               req.params.serviceId != 'all'
               ? {service_id: req.params.serviceId}
               : {}
            )
          }).then(data => {
          res.json({data: data, metadata: {service_name: values[0].name, service_id: values[0].service_id  }});
        }).catch();
    });
  }
});

router.param('endpointId',function (req, res, next, endpointId){
  logger.trace(endpointId);
  const value = Number(endpointId);
  if(endpointId != 'all' && (isNaN(value) || value === Infinity || String(Math.floor(value)) !== endpointId || value < 0)){
    throw new Error('Invalid Endpoint id.');
  }
  next();
})

router.get('/api/data/endpoint/:endpointId/:serviceId/:period', function (req, res, next) {
  logger.trace();
  logger.warn(req.params);
  let user = req.session.user;
  if (!user.is_admin) {
      res.status(403);
      res.send({
        status : false,
        error : 'Permission Denied.'
      });
  } else {
    if (req.params.serviceId != 'all') {
      service = dataController.getService(req.params.serviceId);
    } else {
      service = {name: 'all', service_id: 'all'};
    }
    Promise.all([service]).then(values => {
        dataController.getPeriodCounts(
          req.params.date,
          req.params.duration,
          req.params.interval,
          req.params.datePath,
          {
            endpoint_id: req.params.endpointId,
            ...(
               req.params.serviceId != 'all'
               ? {service_id: req.params.serviceId}
               : {}
            )
          }).then(data => {
          res.json({data: data, metadata: {service_name: values[0].name, service_id: values[0].service_id  }});
        }).catch();
    });
  }
});

router.get('/api/endpoints/:userId', function (req, res, next) {
  logger.trace();
  let user = req.session.user;
  if (req.params.filterUser != user.user_id && !user.is_admin) {
      res.status(403);
      res.send({
        status : false,
        error : 'Permission Denied.'
      });
  } else {
    userController.getUserEndpoints(req.params.userId)
    .then(data => {
      res.json({"data":data})
    }).catch();
  }
});


router.get('/api/tokens/:userId', function (req, res, next) {
  logger.trace();
  let user = req.session.user;
  if (req.params.filterUser != user.user_id && !user.is_admin) {
      res.status(403);
      res.send({
        status : false,
        error : 'Permission Denied.'
      });
  } else {
    userController.getUserTokens(req.params.userId)
    .then(data => {
      res.json({"data":data})
    }).catch();
  }
});


router.get('/api/pricings', function (req, res, next) {
  logger.trace();
  let user = req.session.user;
  if (req.query.user != user.user_id && !user.is_admin) {
      res.status(403);
      res.send({
        status : false,
        error : 'Permission Denied.'
      });
  } else {
    dataController.getPricings(user.user_id).then(data => {
      res.json({"data":data});
    }).catch();
  }
});



router.get('/api/services', function (req, res, next) {
  logger.trace();
  let user = req.session.user;
  if (!user.is_admin) {// TODO filter only users data !!!
      res.status(403);
      res.send({
        status : false,
        error : 'Permission Denied.'
      });
  } else {
    dataController.getServices().then(data => {
      res.json(data);
    }).catch();
  }
});

router.get('/api/users', function (req, res, next) {
  logger.trace();
  let user = req.session.user;
  if (!user.is_admin) {
      res.status(403);
      res.send({
        status : false,
        error : 'Permission Denied.'
      });
  } else {
    dataController.getUsers(user.user_id).then(data => {
      res.json({"data": data});
    }).catch();
  }
});

router.get('/api/ips', function (req, res, next) {
  logger.trace();
  let user = req.session.user;

  if (!user.is_admin) {
      res.status(403);
      res.send({
        status : false,
        error : 'Permission Denied.'
      });
  } else {
    var filter = {};
    ['service', 'service_exc'].forEach( key => {
      var value = Number(req.query[key]);
      if(!(isNaN(value) || value === Infinity || String(Math.floor(value)) !== req.query[key])){
        filter[key] = value;
      }
    });
    const start = req.query.start || (new Date().getFullYear())+'-01-01';
    const end = req.query.end || (new Date().getFullYear()+1)+'-01-01';
    const measure = req.query.measure || 'units';
    const level = req.query.level || 'month';
    const invalid = validateIPsTable(start, end, measure, level);
    if (invalid) {
      res.status(400);
      res.json({ status: false, error: invalid });
      return;
    }
    dataController.getTopIPs(user.user_id,
                            filter,
                            start + ' 00:00:00',
                            end + ' 00:00:00',
                            measure,
                            level,
                            req.query.min_exist || 0,
                            (req.query.tokens_incl && req.query.tokens_incl == 'on') || 0
                            ).then(data => {
      res.json(data);
    }).catch(err => {
      logger.error(err);
      res.status(500);
      res.json({ status: false, error: (err && err.reason) || 'Internal error' });
    });
  }
});

// Every period (month/day) in the range is one column of the pivot table.
// PostgreSQL allows at most 1600 columns, and a wider table is not readable anyway.
const IPS_MAX_COLUMNS = 400;
const IPS_MEASURES = ['units', 'requests', 'body_bytes_sent'];
const IPS_LEVELS = ['month', 'day'];

// Returns an error message for invalid parameters, undefined when they are fine.
function validateIPsTable(start, end, measure, level) {
  if (!IPS_MEASURES.includes(measure)) {
    return `Unknown measure "${measure}".`;
  }
  if (!IPS_LEVELS.includes(level)) {
    return `Unknown level "${level}".`;
  }
  const startDate = moment(start, 'YYYY-MM-DD', true);
  const endDate = moment(end, 'YYYY-MM-DD', true);
  if (!startDate.isValid() || !endDate.isValid()) {
    return 'Start and end have to be dates in format YYYY-MM-DD.';
  }
  const columns = Math.ceil(endDate.diff(startDate, level + 's', true));
  if (columns < 1) {
    return 'End has to be after start.';
  }
  if (columns > IPS_MAX_COLUMNS) {
    return `The range has ${columns} ${level}s, at most ${IPS_MAX_COLUMNS} can be shown. Shorten the range or use a longer level.`;
  }
  return undefined;
}

// run for every request
router.use('/api', function (req, res, next) {
  let token = req.headers['x-access-token'];
  if (!token) {
    logger.trace();
    res.status(401)
    res.send({
      status : false,
      message : 'Authentication token missing.'
    });
  }
  jwt.verify(token, config.jwt.secret, function (err, decoded) {
    if (err) {
      logger.trace();
      res.status(401);
      res.send({
        status : false,
        message : 'Invalid authentication token.'
      });
    }
  });
  next();
});

getToken = (userId) => {
  logger.trace();
  let token = jwt.sign(
      { userId: userId },
        config.jwt.secret,
      { expiresIn: config.jwt.expiresIn }
  );
  return token;
};




module.exports = router;