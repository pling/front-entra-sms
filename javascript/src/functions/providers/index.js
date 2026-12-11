'use strict';

const front = require('./front');
const infobip = require('./infobip');
const soprano = require('./soprano');
const telesign = require('./telesign');

function selectProvider(name) {
    switch (String(name || '').trim().toLowerCase()) {
        case 'front': return front;
        case 'infobip': return infobip;
        case 'soprano': return soprano;
        case 'telesign': return telesign;
        default: return null;
    }
}

module.exports = { selectProvider, front, infobip, soprano, telesign };
