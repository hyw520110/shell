const fs = require('fs');
const temps = fs.readdirSync('/Users/mac/workspace/shell').filter(f => f.startsWith('.analyze') && f.endsWith('.js'));
temps.forEach(f => fs.unlinkSync('/Users/mac/workspace/shell/' + f));
console.log('cleaned:', temps.join(', '));
