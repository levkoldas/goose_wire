// node interop/kdl_suite.mjs <kdl-org/kdl checkout> <isolated npm prefix>
// Corpus: https://github.com/kdl-org/kdl/tree/89c1087d5e7f530de328f18b6a0fad54ca8ea227/tests
// Oracle: npm install --ignore-scripts --prefix <prefix> @bgotink/kdl@0.4.2
import {strict as assert} from 'node:assert';
import {execFileSync} from 'node:child_process';
import {existsSync, mkdtempSync, readdirSync, readFileSync, rmSync} from 'node:fs';
import {createRequire} from 'node:module';
import {tmpdir} from 'node:os';
import {join, resolve} from 'node:path';
import {pathToFileURL} from 'node:url';

const directory = join(process.argv[2], 'tests/test_cases');
const require = createRequire(resolve(process.argv[3], 'package.json'));
const {parse, InvalidKdlError} = await import(pathToFileURL(require.resolve('@bgotink/kdl')));
const inputs = readdirSync(join(directory, 'input')).filter(file => file.endsWith('.kdl')).sort();
assert(inputs.length > 0);

// Compare full semantics, not the reference pretty-printer's layout. Keep
// decimal exponents exact even when they exceed JavaScript's binary64 range.
function scalar(entry) {
    const value = entry.getValue();
    if (typeof value !== 'number') return [entry.getTag(), value];
    let token = entry.value.representation.replaceAll('_', '');
    if (token.startsWith('#')) return [entry.getTag(), {keyword: token}];
    const sign = token.startsWith('-') ? -1n : 1n;
    token = token.replace(/^[+-]/, '');
    if (/^0[box]/.test(token)) token = BigInt(token).toString();
    const [base, power = '0'] = token.split(/[eE]/);
    const [whole, fraction = ''] = base.split('.');
    let coefficient = sign * BigInt(whole + fraction);
    let exponent = BigInt(power) - BigInt(fraction.length);
    if (!coefficient) exponent = 0n;
    while (coefficient && coefficient % 10n === 0n) { coefficient /= 10n; exponent++; }
    return [entry.getTag(), {coefficient, exponent}];
}
function tree(doc) {
    return doc.nodes.map(node => ({
        name: node.getName(), type: node.getTag(),
        args: node.entries.filter(e => e.isArgument()).map(scalar),
        props: new Map(node.entries.filter(e => e.isProperty()).map(e => [e.getName(), scalar(e)])),
        children: node.children ? tree(node.children) : [],
    }));
}
const output = mkdtempSync(join(tmpdir(), 'goose-kdl-'));
try {
    const source = file => join(directory, 'input', file);
    const dest = file => join(output, file);
    const rejected = execFileSync('compiler/build/reproducible/goose', [
        'run', 'interop/kdl_suite.goose', '--offline', '--debug', '--',
        ...inputs.flatMap(file => [source(file), dest(file)]),
    ], {encoding: 'utf8'});
    let passed = 0;
    for (const file of inputs) {
        const valid = !file.endsWith('_fail.kdl');
        assert.equal(existsSync(dest(file)), valid, file + '\n' + rejected.split('\n').filter(line => line.includes(file)).join('\n'));
        const bytes = readFileSync(source(file));
        if (!valid) { assert.throws(() => parse(bytes), InvalidKdlError, file); continue; }
        const observed = tree(parse(readFileSync(dest(file))));
        assert.deepEqual(observed, tree(parse(bytes)), 'differential: ' + file);
        const expected = readFileSync(join(directory, 'expected_kdl', file));
        assert.deepEqual(observed, tree(parse(expected)), 'official: ' + file);
        passed++;
    }
    console.log(`${inputs.length} official KDL cases: ${passed} valid, ${inputs.length - passed} invalid; contiguous + byte feeds + @bgotink/kdl`);
} finally {
    rmSync(output, {recursive: true, force: true});
}
