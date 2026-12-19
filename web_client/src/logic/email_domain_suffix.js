import { emailTlds } from './email_tlds.g.js';

// Syntax and requiredness belong to the caller. This is not a deliverability check.
export function classifyEmailDomainSuffix(email) {
    const value = email.trim();
    const domain = value.slice(value.lastIndexOf('@') + 1);
    const suffix = domain.slice(domain.lastIndexOf('.') + 1).toLowerCase();
    return { suffix, status: emailTlds.has(suffix) ? 'knownSuffix' : 'unrecognizedSuffix' };
}

// Exact matches only. A suggested domain never changes suffix validation.
const domainCorrections = new Map([
    ['gmail.cz', 'gmail.com'],
    ['gmial.com', 'gmail.com'],
    ['gmal.com', 'gmail.com'],
    ['gmai.com', 'gmail.com'],
    ['seznm.cz', 'seznam.cz'],
    ['sezanm.cz', 'seznam.cz'],
]);

export function suggestedEmailDomain(email) {
    return domainCorrections.get(email.slice(email.lastIndexOf('@') + 1).toLowerCase());
}
